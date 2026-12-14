import CryptoKit
import Foundation

// 自更新：把 GitHub release 里的 `Keyland-<版本>.app.zip` 就地装到现在的 `.app` 上。
//
// 信任链写清楚（跟 §3 的 KEK 同款问题）：GitHub + HTTPS 之外，zip 的 SHA-256 还要跟发布里的
// `SHA256SUMS` 对一遍 —— 两个资产同源，防的是传输损坏和资产被单独替换这种粗糙情形。
// 没有代码签名校验（Apple 开发者账号下来之前，包本来就是 ad-hoc 签的），所以不做签名的表演。
// zip 解出来的 .app 不带 quarantine（是我们自己下的，不是浏览器代下的），Gatekeeper 不拦。
//
// 换包的顺序是死的：旧包挪成 `.old-<时间戳>` → 新包就位 → 任何一步失手就把旧包挪回来 →
// 旧包的删除交给延后的 shell（正在跑的进程，文件删不掉）。

public enum Update {
    /// 从 releases 的 JSON 里找某个 tag 的两个资产地址（app 的 zip 与校验和）。
    /// 找 `*.app.zip` 里名字带版本号的那个 —— 发版脚本就产这一个 zip。
    public static func assets(in releases: JSONValue, tag: String) -> (zip: URL, sums: URL)? {
        guard let list = releases.arrayValue else { return nil }
        for entry in list {
            guard let obj = entry.objectValue,
                  obj["tag_name"]?.stringValue == tag,
                  let assetList = obj["assets"]?.arrayValue
            else { continue }
            var zip: URL?
            var sums: URL?
            for a in assetList {
                guard let ao = a.objectValue,
                      let name = ao["name"]?.stringValue,
                      let link = ao["browser_download_url"]?.stringValue,
                      let url = URL(string: link)
                else { continue }
                if name.hasSuffix(".app.zip") { zip = url }
                if name == "SHA256SUMS" { sums = url }
            }
            if let zip, let sums { return (zip, sums) }
        }
        return nil
    }

    /// `SHA256SUMS` 里给文件名找期望的哈希（`<hex>  <name>` 两列，名字可能带路径）。
    public static func expectedSHA256(in sums: String, for name: String) -> String? {
        for line in sums.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2, parts[1] == name || parts[1].hasSuffix("/" + name) else { continue }
            return String(parts[0]).lowercased()
        }
        return nil
    }

    /// 解出来的 `.app` 换到 target（`.app` 路径）上。返回旧包挪去的路径。
    /// `reopen` 时把 `open` 排到 3 秒后 —— 先让调用方把旧进程收干净，新的再起来。
    @discardableResult
    public static func swapApp(from extractedApp: URL, to target: String, reopen: Bool = true,
                               log: (String) -> Void) throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target) else { throw KeylandError("要更新的包不在：\(target)") }
        let old = target + ".old-\(Int(Date().timeIntervalSince1970))"
        do { try fm.moveItem(atPath: target, toPath: old) }
        catch { throw KeylandError("旧包挪不开（开着别的实例？）：\(error.localizedDescription)") }
        do { try fm.moveItem(atPath: extractedApp.path, toPath: target) }
        catch {
            try? fm.moveItem(atPath: old, toPath: target)   // 回滚：不能让用户连旧的都没有
            throw KeylandError("新包没放进去（已还原旧包）：\(error.localizedDescription)")
        }
        log("换好了：\(target)")
        if reopen {
            spawn(["/bin/sh", "-c", "sleep 3; /usr/bin/open " + shellQuote(target)])
        }
        spawn(["/bin/sh", "-c", "sleep 8; /bin/rm -rf " + shellQuote(old)])
        return old
    }

    /// 一条龙：查 → 下 zip 与校验和 → 对哈希 → 解包 → 换包。`appPath` 不给就用自己所在的 `.app`。
    /// 只负责装好；重启（`open`）排在换包里，进程退出是调用方的事。
    public static func install(current: Semver, appPath: String? = nil,
                               log: (String) -> Void) throws {
        let releases = try UpdateCheck.fetch()
        guard let info = UpdateCheck.latest(in: releases, current: current) else {
            throw KeylandError("releases 里没认出可用的版本")
        }
        guard info.version > current else { throw KeylandError("已是最新（\(current)）") }
        guard let (zipURL, sumsURL) = assets(in: releases, tag: info.tag) else {
            throw KeylandError("发布 \(info.tag) 里没有 app.zip 或 SHA256SUMS")
        }
        let zipName = zipURL.lastPathComponent
        log("下校验和：\(sumsURL.lastPathComponent)")
        let sums = String(decoding: try download(sumsURL), as: UTF8.self)
        guard let want = expectedSHA256(in: sums, for: zipName) else {
            throw KeylandError("SHA256SUMS 里没有 \(zipName) 的一行，不装")
        }
        log("下 app：\(zipName)")
        let zipData = try download(zipURL)
        let got = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
        guard got == want else {
            throw KeylandError("哈希对不上（下到 \(got) ≠ 发布的 \(want)），不装")
        }
        log("哈希对上了（\(got)）")

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let zipFile = tmp.appendingPathComponent(zipName)
        try zipData.write(to: zipFile)
        let unzipped = tmp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: unzipped, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipFile.path, unzipped.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw KeylandError("解包失败（ditto \(ditto.terminationStatus)）") }
        guard let app = try FileManager.default.contentsOfDirectory(at: unzipped, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" })
        else { throw KeylandError("zip 里没有 .app") }

        let target = appPath ?? (Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath : nil)
        guard let target else {
            throw KeylandError("跑的不是 .app 里那份二进制，没有包可换 —— keyland update --app /Applications/Keyland.app 指一个")
        }
        try swapApp(from: app, to: target, log: log)
    }

    // MARK: - 小工具

    /// 给 `sh -c` 拼命令用：单引号包住，行里的单引号按 shell 规矩拆开重拼。
    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 放手不管的子进程（`open` 重启、延后删旧包都用它）。
    static func spawn(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    static func download(_ url: URL) throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.setValue("keyland/\(AgentRouter.version) (update)", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        var failed: Error?
        URLSession.shared.dataTask(with: req) { data, _, error in
            got = data
            failed = error
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + .seconds(120)) == .timedOut {
            throw KeylandError("下载超时：\(url.lastPathComponent)")
        }
        if let failed { throw KeylandError("下载失败：\(failed.localizedDescription)") }
        guard let got, !got.isEmpty else { throw KeylandError("下载没拿到数据：\(url.lastPathComponent)") }
        return got
    }
}
