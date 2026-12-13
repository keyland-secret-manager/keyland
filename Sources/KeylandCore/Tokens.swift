import Foundation

// token 的"种类"：形状 + **谁能造出这一串**。
//
// 分成"本地能造"和"只有对方签发才有用"两类是有原因的：本地随机拼一条 `ghp_…` 出来，形状跟
// GitHub 真发的那条一模一样，但 GitHub 根本不认。工具要是悄悄把它存进库、再报一句"轮换完成"，
// 用户就带着一条废品去 GitHub 了 —— 那比不做还糟。所以本地只造"接收方是我们自己、或者只要熵够
// 就行"的串；provider 那一类**只做校验与提示**。校验不是摆设：粘贴被截断是天天发生的真事故，
// 存进去三个月后才发现少了四个字符，那种排查最值钱。

public enum TokenIssuer: Sendable, Equatable {
    /// 本地生成就能直接用（接收方是我们自己，或只要求熵够）
    case local
    /// 只有 `name` 签发的才有用；本地造不出来，这里只校验形状
    case provider(String)

    public var label: String {
        switch self {
        case .local: return "本地可生成"
        case .provider(let n): return "\(n)才能签发"
        }
    }
    public var isLocal: Bool { self == .local }

    /// provider 名字 → 去哪儿签/换这一条。没装插件时默认步骤得有句人话可说；
    /// 插件能做得更细（`install` 钩子就是干这个的）。
    public static let urls: [String: String] = [
        "GitHub": "https://github.com/settings/tokens",
        "AWS": "https://console.aws.amazon.com/iam/home#/security_credentials",
        "Stripe": "https://dashboard.stripe.com/apikeys",
    ]
}

public struct TokenFormat: Sendable {
    public let id: String
    public let label: String
    /// 一句用途，`gen ls` 里显示，也用在拒绝生成的话里
    public let usage: String
    public let issuer: TokenIssuer
    /// 生成；provider 那类是 nil
    public let make: (@Sendable () -> String)?
    /// 形状对不对。nil = 对得上；否则一句能照着改的话
    public let check: @Sendable (String) -> String?
    /// 去哪儿签/换这一条（provider 那类才有）。默认步骤把它摆出来，插件请求里也带着。
    public var issuerURL: String? {
        if case .provider(let who) = issuer { return TokenIssuer.urls[who] }
        return nil
    }

    /// `public_hint` 里放的东西：认得出"是哪一条"就够。整串不该出现在 `ls`、菜单与备份的
    /// 明文头里 —— 提示字段本来就不是密文。
    public func hint(_ value: String) -> String { Tokens.headTail(value) }
}

public enum RotationError: Error, CustomStringConvertible, LocalizedError {
    /// 这一种只有对方能签发，本地"轮换"出来的必然是废品
    case providerIssued(TokenFormat)

    public var description: String {
        switch self {
        case .providerIssued(let f):
            let who: String
            if case .provider(let n) = f.issuer { who = n } else { who = "签发方" }
            return "\(f.label) 只有 \(who) 能签发：本地重新生成只会造出一条形状对、但没人认的废品。"
                + "去 \(who) 那边重新签发，再存回这一条"
        }
    }

    /// 跟 `KeylandError` 一样两个都implement：只给 `description` 的话，走
    /// `localizedDescription` 的调用方会拿到"未能完成操作。（RotationError错误0。）"。
    public var errorDescription: String? { description }
}

public enum Tokens {
    // MARK: - 字母表
    static let hexChars = Array("0123456789abcdef")
    static let base62 = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    /// AWS access key id 的字符集：A-Z 加 2-7（没有 0 1 8 9，省得跟 O I L S 混）
    static let base32Upper = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    static let base64url = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    // MARK: - 表
    //
    // 顺序就是 `infer` 的优先级：先认前缀独特的，再认长度独特的。`base62-40` 必须排在
    // `github-webhook` 后面 —— 40 位 hex 同时也是合法的 base62 串。
    public static let all: [TokenFormat] = [hex32, githubWebhook, base64url32, base62_40,
                                            githubPAT, githubFine, awsKeyID, awsSecret, stripeKey, jwt]

    public static let hex32 = TokenFormat(
        id: "hex32", label: "32 字节随机数（64 位 hex）",
        usage: "自家 API key、HMAC 材料、任何「只要熵够」的地方",
        issuer: .local, make: { Tokens.hex(32) }, check: Tokens.pure(hexChars, 64))

    public static let githubWebhook = TokenFormat(
        id: "github-webhook", label: "40 位 hex（SHA-1 摘要长度）",
        usage: "GitHub webhook 的 secret：GitHub 那边填 `sha1=<这一串>`，库里存的是等号后面那截",
        issuer: .local, make: { Tokens.hex(20) }, check: Tokens.pure(hexChars, 40))

    public static let base64url32 = TokenFormat(
        id: "base64url32", label: "32 字节随机数（43 位 base64url，无填充）",
        usage: "OAuth state、PKCE verifier、一次性随机串：URL 里能直接放",
        issuer: .local, make: { Tokens.base64url(32) }, check: Tokens.pure(base64url, 43))

    public static let base62_40 = TokenFormat(
        id: "base62-40", label: "40 位 base62（字母数字，无符号）",
        usage: "自家系统的用户可键入 token：没有 +/= 就不用担心 URL 与 shell 转义",
        issuer: .local, make: { Tokens.pick(base62, 40) }, check: Tokens.pure(base62, 40))

    public static let githubPAT = TokenFormat(
        id: "github-pat", label: "GitHub 经典 PAT（`ghp_` + 36 位）",
        usage: "GitHub 网页上 Developer settings → Fine-grained/Tokens 里签的那条",
        issuer: .provider("GitHub"), make: nil,
        check: Tokens.shape(prefix: "ghp_", body: 36, alphabet: Set(base62),
                            also: [("github_pat_", "那是 fine-grained 的样式，改用 --format github-fine")]))

    public static let githubFine = TokenFormat(
        id: "github-fine", label: "GitHub fine-grained PAT（`github_pat_` + 22 + `_` + 59）",
        usage: "GitHub 上勾了权限范围的那种 token",
        issuer: .provider("GitHub"), make: nil,
        check: Tokens.fineGrained)

    public static let awsKeyID = TokenFormat(
        id: "aws-key-id", label: "AWS access key id（`AKIA` + 16 位大写 base32）",
        usage: "AWS IAM 用户的 Access key ID（配 aws-secret 那条一起存）",
        issuer: .provider("AWS"), make: nil,
        check: Tokens.shape(prefix: "AKIA", body: 16, alphabet: Set(base32Upper),
                            alphabetName: "A-Z 与 2-7",
                            also: [("ASIA", "那是 STS 临时凭据的 key id，几小时就废，不该长期存进库")]))

    public static let awsSecret = TokenFormat(
        id: "aws-secret", label: "AWS secret access key（40 位 base64 字符集）",
        usage: "创建 access key 时只弹一次的那个 Secret access key",
        issuer: .provider("AWS"), make: nil,
        check: Tokens.pure(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/+"), 40))

    public static let stripeKey = TokenFormat(
        id: "stripe-key", label: "Stripe secret key（`sk_live_`/`sk_test_`/`rk_*_` + 24 位以上）",
        usage: "Stripe 后台签发的服务端 key；`rk_` 是受限 key",
        issuer: .provider("Stripe"), make: nil, check: Tokens.stripe)

    public static let jwt = TokenFormat(
        id: "jwt", label: "JWT（三段 base64url，头部带 `alg`）",
        usage: "不透明 bearer。keyland 不签 JWT（没有你的签名密钥），只认形状",
        issuer: .provider("签发方"), make: nil, check: Tokens.jwtCheck)

    // MARK: - 查表

    public static func find(_ id: String) -> TokenFormat? {
        all.first { $0.id == id }
    }

    /// 这条值像哪一种（按 `all` 的顺序取第一个形状对得上的）。
    public static func infer(_ value: String) -> TokenFormat? {
        all.first { $0.check(value) == nil }
    }

    /// 按种类生成一条。provider 那类抛 `RotationError`：本地"造"出来的东西没人认，
    /// 悄悄做了比报错伤人得多。轮换与 `gen` 共用这一处，拒绝的规则只写一遍。
    public static func generate(as id: String) throws -> String {
        guard let format = find(id) else { throw KeylandError("不认识的 token 种类「\(id)」") }
        guard let make = format.make else { throw RotationError.providerIssued(format) }
        let made = make()
        // 自己造的串过不了自己的校验 = 表和校验器写拧了，这种不一致不能留到线上
        if let problem = format.check(made) {
            throw KeylandError("内部错误：\(format.id) 生成的值过不了自己的校验（\(problem)）")
        }
        return made
    }

    // MARK: - 提示字段

    static func head(_ s: String) -> String { String(s.prefix(8)) }

    /// `ghp_live…c123` 那种：头 8 位 + 尾 4 位。短于 16 位的也只打头尾，宁可看不出全貌。
    public static func headTail(_ s: String) -> String {
        let chars = Array(s)
        if chars.count <= 12 { return String(chars.prefix(4)) + "…" }
        return String(chars.prefix(8)) + "…" + String(chars.suffix(4))
    }

    // MARK: - 生成

    /// 均匀取样：`256 % n` 那段余数走拒绝采样。密码学用途不该有取模偏差。
    static func pick(_ alphabet: [Character], _ length: Int) -> String {
        let n = alphabet.count
        precondition(n >= 2 && n <= 256, "字母表得是 2-256 个字符")
        let limit = 256 - (256 % n)
        var out = ""
        out.reserveCapacity(length)
        var buf = Util.randomBytes(length + 16)
        var i = 0
        while out.count < length {
            if i >= buf.count {
                buf = Util.randomBytes(length + 16)
                i = 0
            }
            let b = Int(buf[i])
            i += 1
            if b < limit { out.append(alphabet[b % n]) }
        }
        return out
    }

    static func hex(_ byteCount: Int) -> String {
        Util.randomBytes(byteCount).map { String(format: "%02x", $0) }.joined()
    }

    /// 32 字节 → 43 位 base64url（32 B 的 base64 是 44 位，去掉那个 `=`）
    static func base64url(_ byteCount: Int) -> String {
        Util.randomBytes(byteCount).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - 校验器

    /// 整串都得是 `alphabet` 里的字符，长度正好 `length`
    static func pure(_ alphabet: [Character], _ length: Int) -> @Sendable (String) -> String? {
        let set = Set(alphabet)
        let described: String
        if set == Set(hexChars) { described = "0-9a-f" }
        else if set.contains("-") { described = "A-Z a-z 0-9 - _" }
        else if set.contains("/") { described = "A-Z a-z 0-9 / +" }
        else { described = "字母数字" }
        return { value in
            if value.count != length {
                return "长度是 \(value.count) 位，这一种应该是 \(length) 位"
                    + (value.count < length ? "（少的那截基本就是粘贴被截断了）" : "")
            }
            if let at = value.firstIndex(where: { !set.contains($0) }) {
                let n = value.distance(from: value.startIndex, to: at) + 1
                return "第 \(n) 位是「\(value[at])」，这一种只用 \(described)"
            }
            return nil
        }
    }

    /// 前缀 + 定长主体
    static func shape(prefix: String, body: Int, alphabet: Set<Character>, alphabetName: String = "字母数字",
                      also: [(String, String)] = []) -> @Sendable (String) -> String? {
        return { value in
            guard let other = also.first(where: { value.hasPrefix($0.0) }) else {
                if value.hasPrefix(prefix) {
                    let rest = String(value.dropFirst(prefix.count))
                    if rest.count != body {
                        return "\(prefix) 后面是 \(rest.count) 位，应该是 \(body) 位"
                            + (rest.count < body ? "（少的那截基本就是粘贴被截断了）" : "")
                    }
                    if let at = rest.firstIndex(where: { !alphabet.contains($0) }) {
                        let n = rest.distance(from: rest.startIndex, to: at) + 1
                        return "\(prefix) 后面第 \(n) 位是「\(rest[at])」，这一种只用 \(alphabetName)"
                    }
                    return nil
                }
                return "不是 \(prefix) 开头（这条开头是「\(String(value.prefix(6)))」）"
            }
            return "这条是 \(other.0) 开头：\(other.1)"
        }
    }

    @Sendable static func fineGrained(_ value: String) -> String? {
        let prefix = "github_pat_"
        guard value.hasPrefix(prefix) else {
            return "不是 \(prefix) 开头（这条开头是「\(String(value.prefix(12)))」），经典 PAT 用 --format github-pat"
        }
        let rest = Array(value.dropFirst(prefix.count))
        guard let us = rest.firstIndex(of: "_") else {
            return "\(prefix) 后面应该是 22 位 + 「_」 + 59 位，这条没找到那个「_」"
        }
        let head = rest[..<us]
        let tail = rest[rest.index(after: us)...]
        let set = Set(base62)
        if head.count != 22 { return "「_」前面是 \(head.count) 位，应该是 22 位" }
        if tail.count != 59 { return "「_」后面是 \(tail.count) 位，应该是 59 位（少的那截基本就是粘贴被截断了）" }
        if head.contains(where: { !set.contains($0) }) || tail.contains(where: { !set.contains($0) }) {
            return "主体里出现了字母数字之外的字符"
        }
        return nil
    }

    @Sendable static func stripe(_ value: String) -> String? {
        let prefixes = ["sk_live_", "sk_test_", "rk_live_", "rk_test_"]
        guard let p = prefixes.first(where: { value.hasPrefix($0) }) else {
            return "不是 \(prefixes.joined(separator: "/")) 任何一个开头（这条开头是「\(String(value.prefix(8)))」）"
        }
        let rest = Array(value.dropFirst(p.count))
        if rest.count < 24 { return "\(p) 后面只有 \(rest.count) 位，Stripe 的 key 至少 24 位（短的那条多半没复制全）" }
        let set = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        if let bad = rest.first(where: { !set.contains($0) }) {
            return "主体里有「\(bad)」，Stripe 的 key 只用字母数字"
        }
        return nil
    }

    @Sendable static func jwtCheck(_ value: String) -> String? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count != 3 {
            return "按「.」切开是 \(parts.count) 段，JWT 应该是三段（header.payload.signature）"
        }
        // 三段都要是 base64url 字符集；signature 允许空串（`alg=none` 那种未签名的），
        // 但那是"这串没签名"的线索，值得单独说一句
        let set = Set(base64url)
        for (i, p) in parts.enumerated() where !p.allSatisfy({ set.contains($0) }) {
            return "第 \(i + 1) 段里有 base64url 之外的字符"
        }
        if parts[2].isEmpty { return "第三段是空的：这条没签名" }
        if parts[0].count < 8 { return "第一段只有 \(parts[0].count) 位，不像 JWT 的 header" }
        guard let raw = base64urlDecode(String(parts[0])),
              let header = try? JSON.parse(raw) else {
            return "第一段解不出 JSON，不是 JWT 的 header"
        }
        if header["alg"]?.stringValue == nil { return "header 里没有 \"alg\"，不是 JWT" }
        return nil
    }

    private static func base64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}
