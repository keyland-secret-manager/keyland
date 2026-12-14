import Foundation

// 更新监测：问 GitHub 的 releases，比 semver，有新的就说。
//
// 边界写清楚：这一步**会联网**（api.github.com，10 秒超时），只读公开的 releases 列表，
// 不带任何本机信息（没有 token、不报版本使用情况）。失败不算病：job 会把原因留在
// last_error 与日志里，不弹通知打扰人 —— 断网的时候每 24 小时弹一次"查不到更新"是骚扰。

/// 版本号：`v0.2.0-beta.1` / `0.2.0` 这种。比较按 semver 的规矩：
/// 同号的 prerelease 排在正式版**前面**（它就是更早的产物），prerelease 之间按段比。
public struct Semver: Sendable, Comparable, Equatable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    /// "beta.1" 这种；nil = 正式版
    public let prerelease: String?

    public init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("v") || s.hasPrefix("V") { s = String(s.dropFirst()) }
        let dash = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let head = dash[0].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard head.count == 3,
              let major = Int(head[0]), let minor = Int(head[1]), let patch = Int(head[2]),
              major >= 0, minor >= 0, patch >= 0
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = dash.count > 1 ? String(dash[1]) : nil
    }

    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.map { "-\($0)" } ?? "")
    }

    public static func < (lhs: Semver, rhs: Semver) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (.some, nil): return true    // 0.2.0-beta.1 < 0.2.0
        case (nil, .some): return false
        case let (l?, r?): return l.lexicographicSemverCompare(r)
        }
    }
}

private extension String {
    /// prerelease 逐段比：纯数字段按数字，否则按字典序（semver 规矩的简化版：
    /// 数字 < 字母那段原文是"数字段排在字母段前"，这里数字段先转数字比，够用且可测）。
    func lexicographicSemverCompare(_ other: String) -> Bool {
        let a = self.split(separator: ".").map(String.init)
        let b = other.split(separator: ".").map(String.init)
        for (x, y) in zip(a, b) {
            if x == y { continue }
            switch (Int(x), Int(y)) {
            case let (nx?, ny?): return nx < ny
            case (.some, nil): return true
            case (nil, .some): return false
            default: return x < y
            }
        }
        return a.count < b.count   // 前缀相同，段少的更早（1.0-beta < 1.0-beta.1）
    }
}

public struct UpdateInfo: Sendable, Equatable {
    public let version: Semver
    public let tag: String
    public let url: String
}

public enum UpdateCheck {
    /// 从 GitHub `/releases` 的响应里挑最新一版（含 prerelease，跳过 draft）。
    ///
    /// 稳定版用户不追 prerelease：最新是 prerelease 而你现在是正式版时，退回最新的正式版 ——
    /// 拿 0.3.0-beta.1 去催 0.2.0 的用户升级是找骂。beta 用户反过来都能收到。
    public static func latest(in releases: JSONValue, current: Semver) -> UpdateInfo? {
        guard let list = releases.arrayValue else { return nil }
        var best: UpdateInfo?
        var bestStable: UpdateInfo?
        for entry in list {
            guard let obj = entry.objectValue,
                  (obj["draft"]?.boolValue ?? false) == false,
                  let tag = obj["tag_name"]?.stringValue,
                  let ver = Semver(tag),
                  let url = obj["html_url"]?.stringValue
            else { continue }
            let info = UpdateInfo(version: ver, tag: tag, url: url)
            if best == nil || ver > best!.version { best = info }
            if ver.prerelease == nil, (bestStable == nil || ver > bestStable!.version) { bestStable = info }
        }
        guard let best else { return nil }
        if current.prerelease == nil, best.version.prerelease != nil { return bestStable }
        return best
    }

    /// 拉 GitHub 的 releases（只读公开列表，10 秒超时）。
    public static func fetch(owner: String = "keyland-secret-manager", repo: String = "keyland") throws -> JSONValue {
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=20") else {
            throw KeylandError("拼不出更新检查的地址（\(owner)/\(repo)）")
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        // GitHub API 没有 User-Agent 会回 403
        req.setValue("keyland/\(AgentRouter.version) (update-check)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        var failed: Error?
        URLSession.shared.dataTask(with: req) { data, _, error in
            got = data
            failed = error
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + .seconds(15)) == .timedOut {
            throw KeylandError("更新检查：api.github.com 15 秒没回话（网络？）")
        }
        if let failed { throw KeylandError("更新检查失败：\(failed.localizedDescription)") }
        guard let got else { throw KeylandError("更新检查：GitHub 没给数据") }
        return try JSON.parse(got)
    }

    /// 查一次：拉 + 比。`upToDate` 时 `latest` 也有值（就是你自己这版），调用方好记账。
    public static func check(current: Semver) throws -> (upToDate: Bool, latest: UpdateInfo) {
        let releases = try fetch()
        guard let latest = latest(in: releases, current: current) else {
            throw KeylandError("更新检查：releases 里没认出版本号（现在 \(current)）")
        }
        return (latest.version <= current, latest)
    }
}
