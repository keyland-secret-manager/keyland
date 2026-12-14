import CryptoKit
import Foundation

// 插件的安装、模版与更新。市场解析在 Market.swift（照 Claude Code 的 marketplace 模式）。
//
// 装的来源两种：`.zip` 的 URL/本地路径，或者"目录基址"URL（`…/plugins/hello/` 这种 ——
// 直接拉 `plugin.json` 与它声明的脚本，市场放在 GitHub 仓库里就靠这个，不用先打包）。
// 装的落点只有一处：`<KEYLAND_HOME>/plugins/<manifest.name>`。装前先解到临时目录、
// `Plugins.load` 验过（有 problems 就拒收，除非 force）—— 装歪的插件不该静默进目录。
// 每个装进来的插件留一份 `keyland-install.json`（来源/市场/内容哈希）—— 回源自动更新靠它。

public enum PluginInstaller {
    /// 装机记录（`<插件目录>/keyland-install.json`）。
    public struct InstallRecord: Sendable, Equatable {
        public let source: String     // 解析后的来源（目录基址 / zip URL / 本地路径）
        public let market: String?    // 来自哪个市场（手动装的没有）
        public let name: String
        public let installedAt: Int
        public let sha256: String     // 内容哈希（除掉记录文件本身）

        static let fileName = "keyland-install.json"
    }

    /// 装一个插件。`source` 是 `.zip`（URL 或本地路径）或目录基址 URL（`/` 结尾）。
    /// 有 `market`/`pluginName` 就记进装机记录（回源更新用）。
    @discardableResult
    public static func install(from source: String, paths: VaultPaths,
                               force: Bool = false, pluginName: String? = nil,
                               market: String? = nil) throws -> Plugin {
        let staging = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-plugin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let dir = try nameToManifest(try fetchInto(source: source, staging: staging), staging: staging)
        let plugin = Plugins.load(dir: dir)
        guard plugin.problems.isEmpty || force else {
            throw KeylandError("这个插件装不了（要强装给 force）：\n  " + plugin.problems.joined(separator: "\n  "))
        }
        let name = plugin.manifest.name
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw KeylandError("插件名不合法：\(name)")
        }
        let target = paths.pluginsDir.appendingPathComponent(name)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            guard force else { throw KeylandError("已经装了同名插件：\(name)（换名或 force 覆盖）") }
            try fm.removeItem(at: target)
        }
        try fm.createDirectory(at: paths.pluginsDir, withIntermediateDirectories: true)
        try writeRecord(in: dir, source: source, market: market,
                        name: pluginName ?? name, installedAt: Util.now())
        try fm.moveItem(at: dir, to: target)
        return Plugins.load(dir: target)
    }

    /// 卸载：删掉 `<pluginsDir>/<name>` 整个目录。
    public static func remove(named name: String, paths: VaultPaths) throws {
        let target = paths.pluginsDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw KeylandError("没装叫 \(name) 的插件（keyland plugin ls）")
        }
        try FileManager.default.removeItem(at: target)
    }

    /// 回源更新：有装机记录的逐个重新抓，内容哈希变了就换。手动放的（没记录）不动，只报。
    /// 返回每个插件的结果。
    public static func update(paths: VaultPaths) throws -> [(name: String, updated: Bool, note: String)] {
        var out: [(String, Bool, String)] = []
        for plugin in Plugins.discover(paths: paths) {
            let name = plugin.manifest.name
            guard let record = readRecord(in: plugin.dir) else {
                out.append((name, false, "没装机记录（手动放的），跳过"))
                continue
            }
            let staging = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("kl-upd-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: staging) }
                let fresh = try nameToManifest(try fetchInto(source: record.source, staging: staging), staging: staging)
                let newHash = try contentHash(of: fresh)
                guard newHash != record.sha256 else {
                    out.append((name, false, "没变"))
                    continue
                }
                let freshPlugin = Plugins.load(dir: fresh)
                guard freshPlugin.problems.isEmpty else {
                    out.append((name, false, "新的那份装不了：" + freshPlugin.problems.joined(separator: "；")))
                    continue
                }
                try writeRecord(in: fresh, source: record.source, market: record.market,
                                name: record.name, installedAt: Util.now())
                let target = paths.pluginsDir.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: fresh, to: target)
                out.append((name, true, "更新了（\(record.sha256.prefix(8)) → \(newHash.prefix(8))）"))
            } catch {
                out.append((name, false, "回源失败：\(error)"))
            }
        }
        return out
    }

    /// staging 里的目录名是临时的（copied / unzipped / from-url）—— 按 manifest 的名字就地改名
    /// 再交出去，不然"名字和目录名一致"那条校验会把所有外来安装都拒掉。
    static func nameToManifest(_ dir: URL, staging: URL) throws -> URL {
        let data = (try? Data(contentsOf: dir.appendingPathComponent("plugin.json"))) ?? Data()
        guard let name = (try? JSON.parse(data))?["name"]?.stringValue,
              !name.isEmpty, !name.contains("/") else { return dir }  // 名字读不出就原样，后面校验会说话
        let named = staging.appendingPathComponent(name)
        if named.path != dir.path {
            try? FileManager.default.moveItem(at: dir, to: named)
        }
        return named
    }

    // MARK: - 装机记录与内容哈希

    static func writeRecord(in dir: URL, source: String, market: String?,
                            name: String, installedAt: Int) throws {
        let sha = try contentHash(of: dir)
        var obj: [String: JSONValue] = [
            "source": .string(source),
            "name": .string(name),
            "installedAt": .int(installedAt),
            "sha256": .string(sha),
        ]
        if let market { obj["market"] = .string(market) }
        let data = Data(JSONValue.object(obj).serialized())
        try data.write(to: dir.appendingPathComponent(InstallRecord.fileName))
    }

    static func readRecord(in dir: URL) -> InstallRecord? {
        let url = dir.appendingPathComponent(InstallRecord.fileName)
        guard let data = try? Data(contentsOf: url), let json = try? JSON.parse(data),
              let source = json["source"]?.stringValue, let sha = json["sha256"]?.stringValue
        else { return nil }
        return InstallRecord(source: source,
                             market: json["market"]?.stringValue,
                             name: json["name"]?.stringValue ?? "",
                             installedAt: json["installedAt"]?.intValue ?? 0,
                             sha256: sha)
    }

    /// 插件内容的哈希：所有文件（除装机记录）按相对路径排序，路径+内容一起喂 SHA-256。
    static func contentHash(of dir: URL) throws -> String {
        let fm = FileManager.default
        let root = (dir.path as NSString).standardizingPath
        let all = (try? fm.subpathsOfDirectory(atPath: dir.path)) ?? []
        var hasher = SHA256()
        for rel in all.sorted() where rel != InstallRecord.fileName {
            let full = (dir.path as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            hasher.update(data: Data(rel.utf8))
            hasher.update(data: (try? Data(contentsOf: URL(fileURLWithPath: full))) ?? Data())
        }
        _ = root
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 模版脚手架：`plugin.json` + 三个钩子脚本 + README。返回目录路径。
    /// 照着它改就是自己的插件 —— 市场里的 hello-keyland 也是这个形状。
    @discardableResult
    public static func scaffold(name: String, label: String? = nil,
                                into root: URL? = nil) throws -> URL {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.contains("/"), clean != ".", clean != ".." else {
            throw KeylandError("插件名不合法：\(name)")
        }
        let dir = (root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("keyland-plugins", isDirectory: true))
            .appendingPathComponent(clean, isDirectory: true)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dir.path) else {
            throw KeylandError("已经有 \(dir.path) 了 —— 换个名字或先删掉")
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let manifest = """
        {
          "name": "\(clean)",
          "label": "\(label ?? clean)",
          "formats": ["\(clean)-token"],
          "hooks": { "install": "install.sh", "health": "health.sh", "generate": "gen.sh" },
          "needs_value": [],
          "timeout": 20
        }
        """
        try manifest.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)

        let install = """
        #!/bin/sh
        # install 钩子：申请 / 续期的步骤。回 {"steps":[…]}，step 的 kind：
        #   open 打开网页 / input 要人贴值 / copy 从库里取值填表 / run 跑命令 / note 就一句话
        echo '{"steps":[{"kind":"open","url":"https://example.com/tokens","label":"去网页上拿 token"},{"kind":"input","label":"把新值贴回来（keyland set NAME --stdin）"}]}'
        """
        let health = """
        #!/bin/sh
        # health 钩子：到期检测 / 健康检查。回 {"state":"ok|warn|error","detail":"…"}；
        # warn/error 会进系统通知（去重，同一 detail 不刷屏）。
        echo '{"state":"ok","detail":"还没接真检查 —— 改这个脚本"}'
        """
        let gen = """
        #!/bin/sh
        # generate 钩子：生成方案。回 {"value":"…"} —— 网页/CLI 造 token 时按 format 选到它。
        echo '{"value":"replace-me-'$(date +%s)'"}'
        """
        for (file, body) in [("install.sh", install), ("health.sh", health), ("gen.sh", gen)] {
            let url = dir.appendingPathComponent(file)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let readme = """
        # \(clean)

        一个 keyland 插件的模版。装它：`keyland plugin install \(dir.path)`（或把目录发出去，
        别人 zip 了从网页/CLI 装）。

        - `plugin.json`：名字、管哪些 `formats`、钩子指向哪个脚本。
        - `install.sh`：申请 / 续期步骤（回 `{"steps":[…]}`）。
        - `health.sh`：健康 / 到期检查（回 `{"state":"…","detail":"…"}`）。
        - `gen.sh`：生成方案（回 `{"value":"…"}`），页面造 token 的下拉里出现。

        脚本都是直接执行的（记得 shebang）；上手前先 `keyland plugin check \(clean)`。
        """
        try readme.write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return dir
    }

    // MARK: - 抓取

    /// 把来源解到 staging 里，返回插件目录（有 plugin.json 的那层）。
    static func fetchInto(source: String, staging: URL) throws -> URL {
        let fm = FileManager.default
        if source.hasPrefix("http://") || source.hasPrefix("https://") {
            // 目录基址：拉 plugin.json + 它引用的脚本，不用打包
            if source.hasSuffix("/") {
                return try fetchDir(base: source, staging: staging)
            }
            guard let url = URL(string: source) else { throw KeylandError("URL 不对：\(source)") }
            return try unzip(try download(url), staging: staging)
        }
        // 本地：目录直接拷，zip 解开
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source, isDirectory: &isDir) else {
            throw KeylandError("没有这个来源：\(source)")
        }
        if isDir.boolValue {
            let dest = staging.appendingPathComponent("copied", isDirectory: true)
            try fm.copyItem(atPath: source, toPath: dest.path)
            return try locateManifest(in: dest)
        }
        return try unzip(try Data(contentsOf: URL(fileURLWithPath: source)), staging: staging)
    }

    /// 目录基址：`<base>plugin.json` + 它 `hooks` 里引用的每个脚本。
    static func fetchDir(base: String, staging: URL) throws -> URL {
        guard let b = URL(string: base) else { throw KeylandError("URL 不对：\(base)") }
        let dir = staging.appendingPathComponent("from-url", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifestData = try download(b.appendingPathComponent("plugin.json"))
        try manifestData.write(to: dir.appendingPathComponent("plugin.json"))
        guard let json = try? JSON.parse(manifestData),
              let hooks = json["hooks"]?.objectValue else {
            throw KeylandError("plugin.json 里没有 hooks：\(base)")
        }
        for (_, rel) in hooks {
            guard let rel = rel.stringValue, !rel.contains(".."), !rel.hasPrefix("/") else {
                throw KeylandError("钩子路径不合法：\(rel)")
            }
            let script = try download(b.appendingPathComponent(rel))
            let out = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: out.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try script.write(to: out)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.path)
        }
        return dir
    }

    static func unzip(_ data: Data, staging: URL) throws -> URL {
        let fm = FileManager.default
        let zip = staging.appendingPathComponent("plugin.zip")
        try data.write(to: zip)
        let out = staging.appendingPathComponent("unzipped", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, out.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw KeylandError("解包失败（ditto \(ditto.terminationStatus)）") }
        return try locateManifest(in: out)
    }

    /// zip 里 plugin.json 可能在根，也可能裹在一层目录里。
    static func locateManifest(in dir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("plugin.json").path) { return dir }
        let kids = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles])) ?? []
        for kid in kids where fm.fileExists(atPath: kid.appendingPathComponent("plugin.json").path) {
            return kid
        }
        throw KeylandError("来源里没有 plugin.json（zip 里要么在根，要么裹一层目录）")
    }

    /// 下载（市场/目录基址用）。只读公开地址。
    static func download(_ url: URL) throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("keyland (plugin-install)", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        var failed: Error?
        URLSession.shared.dataTask(with: req) { data, _, error in
            got = data
            failed = error
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + .seconds(30)) == .timedOut {
            throw KeylandError("下载超时：\(url.lastPathComponent)")
        }
        if let failed { throw KeylandError("下载失败：\(failed.localizedDescription)") }
        guard let got, !got.isEmpty else { throw KeylandError("下载没数据：\(url.absoluteString)") }
        return got
    }
}
