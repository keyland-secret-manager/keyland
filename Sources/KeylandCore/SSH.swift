import CryptoKit
import Foundation
import Security

public struct ParsedSSHKey: Sendable, Equatable {
    public enum Format: String, Sendable {
        case openssh  // openssh-key-v1（现代默认，公钥明文在文件里）
        case pem      // 老式 PEM（RSA/ECDSA `BEGIN RSA PRIVATE KEY`），离线推不出公钥
    }

    public let format: Format
    public let cipherName: String     // "none" / "aes256-ctr" / ...
    public let kdfName: String        // "none" / "bcrypt"
    public let keyType: String?       // "ssh-ed25519" / "ssh-rsa" / ...；老式 PEM 为 nil
    public let publicKeyBlob: Data?
    public let comment: String?       // openssh 私钥里没有 comment，留给调用方填
    public let kdfOptions: Data       // bcrypt 时是 string salt + uint32 rounds
    public let privateSection: Data   // 原样（可能被加密），未解密

    public var isEncrypted: Bool { cipherName != "none" }
    public var fingerprint: String? { publicKeyBlob.map { SSHKey.fingerprintSHA256(blob: $0) } }
}

/// 解出来的 ed25519 签名材料。只活在内存里（DESIGN §5）。
public struct Ed25519KeyPair: Sendable, Equatable {
    public let seed: Data        // 32 B
    public let publicKey: Data   // 32 B
    public let comment: String?
}

/// OpenSSH 私钥的离线读取（只解析，不解密）。
///
/// 关键点：`openssh-key-v1` 格式里 **公钥 blob 是明文存放的**，即使私钥段被
/// bcrypt+AES 加密。所以指纹可以离线算出来，不需要临时明文落盘、也不需要口令。
/// 老式 PEM（`BEGIN RSA PRIVATE KEY`）没有这个性质 ⇒ `publicKeyBlob == nil`，
/// 那种情况只能靠 `ssh-keygen -y`（要把私钥写成临时文件），M1 不做，交给调用方警告。
public enum SSHKey {
    static let magic = Data("openssh-key-v1\0".utf8)

    private struct Reader {
        let b: [UInt8]
        var i = 0

        mutating func u32() throws -> Int {
            guard b.count - i >= 4 else { throw KeylandError("openssh 私钥被截断（读长度）") }
            let v = (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
            i += 4
            return v
        }

        mutating func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, b.count - i >= n else { throw KeylandError("openssh 私钥被截断（读内容）") }
            defer { i += n }
            return Array(b[i..<(i + n)])
        }

        mutating func data() throws -> Data {
            let n = try u32()
            return Data(try take(n))
        }

        mutating func text() throws -> String {
            String(decoding: try data(), as: UTF8.self)
        }
    }

    /// 从 PEM 文本里取出 base64 主体。
    private static func derBody(_ pem: Data, beginMarker: String, endMarker: String) -> Data? {
        guard let text = String(data: pem, encoding: .utf8) else { return nil }
        guard let begin = text.range(of: beginMarker), let end = text.range(of: endMarker), begin.upperBound <= end.lowerBound
        else { return nil }
        let body = text[begin.upperBound..<end.lowerBound]
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
        return Data(base64Encoded: body)
    }

    public static func parsePrivate(_ pem: Data) throws -> ParsedSSHKey {
        let text = String(decoding: pem, as: UTF8.self)
        guard text.contains("PRIVATE KEY") else {
            throw KeylandError("不像私钥：文件里没有 \"PRIVATE KEY\" 标记（要存公钥/证书请当 secret 存）")
        }
        if let blob = derBody(pem, beginMarker: "-----BEGIN OPENSSH PRIVATE KEY-----",
                              endMarker: "-----END OPENSSH PRIVATE KEY-----") {
            return try parseOpenSSH(blob)
        }
        // 老式 PEM：`proc-type: 4,ENCRYPTED,DEK-MICROSOFT-...` 或 PKCS#8 `ENCRYPTED`
        let legacyEncrypted = text.contains("proc-type: 4,ENCRYPTED") || text.contains("BEGIN ENCRYPTED PRIVATE KEY")
        let type: String?
        if text.contains("BEGIN RSA PRIVATE KEY") { type = "ssh-rsa" }
        else if text.contains("BEGIN DSA PRIVATE KEY") { type = "ssh-dss" }
        else if text.contains("BEGIN EC PRIVATE KEY") { type = "ecdsa-sha2-nistp256" }
        else { type = nil }
        if type == nil, !legacyEncrypted {
            throw KeylandError("认不出的私钥格式：既不是 openssh-key-v1 也不是常见 PEM")
        }
        return ParsedSSHKey(format: .pem, cipherName: legacyEncrypted ? "pem-encrypted" : "none",
                            kdfName: legacyEncrypted ? "pem-dek-info" : "none",
                            keyType: type, publicKeyBlob: nil, comment: nil,
                            kdfOptions: Data(), privateSection: Data())
    }

    private static func parseOpenSSH(_ all: Data) throws -> ParsedSSHKey {
        var r = Reader(b: [UInt8](all))
        let head = try r.take(magic.count)
        guard Data(head) == magic else { throw KeylandError("openssh 私钥 magic 不对") }
        let cipherName = try r.text()
        let kdfName = try r.text()
        let kdfOptions = try r.data()
        let nkeys = try r.u32()
        guard nkeys == 1 else { throw KeylandError("暂不支持一个文件里放多把 key（nkeys=\(nkeys)）") }
        let pubBlob = try r.data()
        guard !pubBlob.isEmpty else { throw KeylandError("openssh 私钥里的公钥 blob 是空的") }
        // 私钥段长度必须和剩余字节吻合：存进去一把被截断的 key 等于让用户以为备份好了。
        // 带认证 tag 的算法（chacha20-poly1305）多 16 B tag，所以允许 privLen + authLen。
        let privLen = try r.u32()
        let remaining = r.b.count - r.i
        let authLen = Self.authTagLen(cipherName)
        guard privLen >= 4, privLen + authLen == remaining else {
            throw KeylandError("openssh 私钥不完整：私钥段声明 \(privLen) B（+\(authLen) B tag），实际剩 \(remaining) B")
        }
        let priv = Data(try r.take(privLen))
        var pr = Reader(b: [UInt8](pubBlob))
        let keyType = try pr.text()
        return ParsedSSHKey(format: .openssh, cipherName: cipherName, kdfName: kdfName,
                            keyType: keyType, publicKeyBlob: pubBlob, comment: nil,
                            kdfOptions: kdfOptions, privateSection: priv)
    }

    /// 有认证 tag 的私钥段算法：长度校验要把它算进去。解密另外拦（见 `ed25519Secret`）。
    static func authTagLen(_ cipherName: String) -> Int {
        cipherName == "chacha20-poly1305@openssh.com" ? 16 : 0
    }

    /// `aes{128,192,256}-ctr` → 密钥字节数；别的算法返回 nil。
    static func aesCTRKeyLen(_ cipherName: String) -> Int? {
        switch cipherName {
        case "aes128-ctr": return 16
        case "aes192-ctr": return 24
        case "aes256-ctr": return 32
        default: return nil
        }
    }

    /// 解出 ed25519 的签名材料（M3 只签 ed25519，见 DESIGN §7）。
    ///
    /// 私钥段**明文**布局（`sshkey.c:2959` 往后）：
    /// `uint32 check; uint32 check; string keytype; string pk(32); string sk(32|64); string comment;`
    /// 末尾填 `1,2,3,…`（`sshkey.c:2969`，校验在 `private2_check_padding`）。
    /// 口令路线是 `bcrypt` 派生 `key || iv` 一次拿全（`sshkey.c:3172`）再 AES-CTR ——
    /// 文件头 kdfoptions 里没有 IV，IV 是派生结果的第 keyLen 字节往后，别去找"存起来的 IV"。
    /// CTR 没有认证 tag ⇒ 完整性只能靠 check1==check2 + 那串填充，两者任一对不上就报口令错。
    public static func ed25519Secret(_ parsed: ParsedSSHKey, passphrase: String = "") throws -> Ed25519KeyPair {
        guard parsed.format == .openssh else {
            throw KeylandError("老式 PEM 私钥解不了（没有 openssh-key-v1 的私钥段），请用 openssh 格式")
        }
        guard parsed.keyType == "ssh-ed25519" else {
            throw KeylandError("暂时只会签 ed25519，这把是 \(parsed.keyType ?? "?")")
        }
        var plain = parsed.privateSection
        if parsed.isEncrypted {
            guard !passphrase.isEmpty else {
                throw KeylandError("这把 key 有口令（\(parsed.cipherName)/\(parsed.kdfName)），先跑 keyland unlock")
            }
            guard parsed.kdfName == "bcrypt" else {
                throw KeylandError("不支持的 kdf：\(parsed.kdfName)（openssh 私钥只认 bcrypt）")
            }
            guard let keyLen = aesCTRKeyLen(parsed.cipherName) else {
                throw KeylandError("不支持的私钥段算法：\(parsed.cipherName)"
                    + "（chacha20-poly1305 那层要单独写；用 ssh-keygen -Z aes256-ctr 重新导一份）")
            }
            var kr = Reader(b: [UInt8](parsed.kdfOptions))
            let salt = try kr.data()
            let rounds = try kr.u32()
            guard rounds >= 1 else { throw KeylandError("bcrypt rounds 是 0，文件不对") }
            guard let derived = BcryptPBKDF.derive(password: Data(passphrase.utf8), salt: salt,
                                                   keyLen: keyLen + 16, rounds: rounds) else {
                throw KeylandError("bcrypt_pbkdf 参数非法（rounds=\(rounds)）")
            }
            plain = try AESCTR.crypt(key: derived[0..<keyLen],
                                     counter: derived[keyLen..<(keyLen + 16)],
                                     parsed.privateSection)
        }
        var pr = Reader(b: [UInt8](plain))
        let check1 = try pr.u32()
        let check2 = try pr.u32()
        guard check1 == check2 else {
            throw KeylandError(parsed.isEncrypted ? "口令不对（check 值不匹配）" : "私钥段 check 值不匹配，文件被改过")
        }
        let keytype = try pr.text()
        guard keytype == "ssh-ed25519" else {
            throw KeylandError("私钥段里的类型是 \(keytype)，和文件头的 \(parsed.keyType ?? "?") 不一致")
        }
        let pk = try pr.data()
        guard pk.count == 32 else { throw KeylandError("ed25519 公钥段得是 32 B，拿到 \(pk.count) B") }
        let sk = try pr.data()
        guard sk.count == 32 || sk.count == 64 else {
            throw KeylandError("ed25519 私钥段得是 32 B（只有 seed）或 64 B（seed||pub），拿到 \(sk.count) B")
        }
        let comment = try pr.text()
        try checkPadding(&pr)
        // 真正的私钥 = 前 32 B；OpenSSH 存的是 seed||pub，Go 那边只存 seed
        let seed = sk.prefix(32)
        // 自证：从 seed 推出的公钥必须就是文件头里那个明文公钥。口令对了但取错了
        // 半截（比如把 pub 当 seed）也会在这里被抓住，不用等 ssh 认证失败再猜。
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            guard key.publicKey.rawRepresentation == pk else {
                throw KeylandError("从私钥段推出的公钥和文件里的对不上")
            }
        } catch let e as KeylandError {
            throw e
        } catch {
            throw KeylandError("ed25519 seed 不能用：\(error)")
        }
        if let blob = parsed.publicKeyBlob {
            var br = Reader(b: [UInt8](blob))
            _ = try br.text()
            let blobPK = try br.data()
            guard blobPK == pk else { throw KeylandError("私钥段里的公钥 ≠ 文件头里的公钥 blob") }
        }
        return Ed25519KeyPair(seed: Data(seed), publicKey: pk,
                              comment: comment.isEmpty ? nil : comment)
    }

    /// `private2_check_padding`：剩余字节必须是 1,2,3,…（255 之后回到 0 继续）。
    private static func checkPadding(_ r: inout Reader) throws {
        var i = 0
        while r.i < r.b.count {
            let pad = try r.take(1)[0]
            i += 1
            guard pad == UInt8(i & 0xff) else {
                throw KeylandError("私钥段填充不对（口令不对或文件被改过）")
            }
        }
    }

    /// 造一对 ed25519，直接产出 openssh-key-v1 的 PEM —— 全程在内存里，密钥材料不落盘（DESIGN §5）。
    /// 布局是 `ed25519Secret` 注释那段的逆过程：check×2、keytype、pk、sk(seed‖pub)、comment、
    /// 1,2,3,… 填到 8 的倍数。测试里拿 `ssh-keygen -y/-lf` 对拍当权威。
    public static func generateEd25519(comment: String = "")
        -> (privatePEM: Data, publicLine: String, fingerprint: String) {
        let priv = Curve25519.Signing.PrivateKey()
        let seed = priv.rawRepresentation            // 32 B
        let pub = priv.publicKey.rawRepresentation   // 32 B

        func u32(_ v: UInt32) -> Data {
            var be = v.bigEndian
            return Data(bytes: &be, count: 4)
        }
        func str(_ d: Data) -> Data { u32(UInt32(d.count)) + d }

        let keytype = Data("ssh-ed25519".utf8)
        let pubBlob = str(keytype) + str(pub)

        let check = UInt32.random(in: .min ... .max)
        var sec = u32(check) + u32(check)
        sec += str(keytype) + str(pub) + str(seed + pub) + str(Data(comment.utf8))
        var pad: UInt8 = 1
        while sec.count % 8 != 0 { sec.append(pad); pad = pad &+ 1 }

        var all = magic + str(Data("none".utf8)) + str(Data("none".utf8)) + str(Data())
        all += u32(1) + str(pubBlob) + str(sec)

        let b64 = all.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        let pem = Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
        return (pem, publicKeyLine(blob: pubBlob, comment: comment) ?? "", fingerprintSHA256(blob: pubBlob))
    }

    /// 造 key 的类型。ed25519 是默认（现代、快、短）；ecdsa 兼容老设备；rsa 给非要不可的旧系统。
    /// 注意：keyland 自带的 ssh agent **只签 ed25519**（DESIGN §7）——别的类型走 `~/.ssh` 文件用。
    public enum KeyType: String, Sendable, CaseIterable {
        case ed25519
        case ecdsaP256 = "ecdsa-p256"
        case rsa2048 = "rsa-2048"
        case rsa3072 = "rsa-3072"
        case rsa4096 = "rsa-4096"
    }

    /// OpenSSH 的默认文件名（不给 `IdentityFile` 时 ssh 自动试这些）—— 新建**留空名字**就用它，
    /// 落盘后别的终端工具不用 `-i` 就能命中（issue #8）。
    public static func defaultName(for type: KeyType) -> String {
        switch type {
        case .ed25519: return "id_ed25519"
        case .ecdsaP256: return "id_ecdsa"
        case .rsa2048, .rsa3072, .rsa4096: return "id_rsa"
        }
    }

    /// 默认名被占就往后缀找（`id_ed25519_2`、`_3`…）：`taken` 是"这名字库里/盘上有没有人用"。
    public static func uniqueName(_ base: String, taken: (String) -> Bool) -> String {
        if !taken(base) { return base }
        var i = 2
        while taken("\(base)_\(i)") { i += 1 }
        return "\(base)_\(i)"
    }

    /// 造一对 key（类型可选），直接产出 openssh-key-v1 的 PEM。全程内存，不落盘（DESIGN §5）。
    /// 每种类型都拿 `ssh-keygen -y/-lf` 对拍过（测试里）；布局照 `sshkey.c` 的私钥段反着写。
    public static func generate(_ type: KeyType = .ed25519, comment: String = "")
        throws -> (privatePEM: Data, publicLine: String, fingerprint: String) {
        switch type {
        case .ed25519:
            return generateEd25519(comment: comment)
        case .ecdsaP256:
            return try generateECDSAP256(comment: comment)
        case .rsa2048:
            return try generateRSA(bits: 2048, comment: comment)
        case .rsa3072:
            return try generateRSA(bits: 3072, comment: comment)
        case .rsa4096:
            return try generateRSA(bits: 4096, comment: comment)
        }
    }

    /// ecdsa-sha2-nistp256。私钥段：keytype、curve 名、Q（65B 未压缩点）、mpint d。
    static func generateECDSAP256(comment: String) throws
        -> (privatePEM: Data, publicLine: String, fingerprint: String) {
        let priv = P256.Signing.PrivateKey()
        let q = priv.publicKey.x963Representation   // 04‖X‖Y，65 B
        let d = priv.rawRepresentation              // 32 B

        let keytype = Data("ecdsa-sha2-nistp256".utf8)
        let curve = Data("nistp256".utf8)
        let pubBlob = str(keytype) + str(curve) + str(q)

        let check = UInt32.random(in: .min ... .max)
        var sec = u32(check) + u32(check)
        sec += str(keytype) + str(curve) + str(q) + mpint(d) + str(Data(comment.utf8))
        sec = pad8(sec)
        return wrap(privateSection: sec, pubBlob: pubBlob, comment: comment)
    }

    /// ssh-rsa。私钥段的 mpint 顺序是 n、e、d、iqmp、p、q（`sshkey.c` 的 `sshkey_rsa_private_serialize`）。
    /// 材料从 SecKey 的 PKCS#1 DER 里挖 —— CryptoKit 没有 RSA。
    static func generateRSA(bits: Int, comment: String) throws
        -> (privatePEM: Data, publicLine: String, fingerprint: String) {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: bits,
            kSecAttrIsPermanent as String: false,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &err) else {
            throw KeylandError("造 RSA-\(bits) 失败：\(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        guard let der = SecKeyCopyExternalRepresentation(key, &err) as Data? else {
            throw KeylandError("取不出 RSA 材料：\(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        let r = try parsePKCS1RSA(der)
        let pubBlob = str(Data("ssh-rsa".utf8)) + mpint(r.e) + mpint(r.n)

        let check = UInt32.random(in: .min ... .max)
        var sec = u32(check) + u32(check)
        sec += str(Data("ssh-rsa".utf8))
        sec += mpint(r.n) + mpint(r.e) + mpint(r.d) + mpint(r.qInv) + mpint(r.p) + mpint(r.q)
        sec += str(Data(comment.utf8))
        sec = pad8(sec)
        return wrap(privateSection: sec, pubBlob: pubBlob, comment: comment)
    }

    /// PKCS#1 `RSAPrivateKey`（SEQUENCE 里 9 个 INTEGER）：version, n, e, d, p, q, dp, dq, qInv。
    struct RSAMaterial { let n, e, d, p, q, qInv: Data }
    static func parsePKCS1RSA(_ der: Data) throws -> RSAMaterial {
        var idx = der.startIndex
        func byte() throws -> UInt8 {
            guard idx < der.endIndex else { throw KeylandError("RSA DER 截断") }
            defer { idx = der.index(after: idx) }
            return der[idx]
        }
        func take(_ n: Int) throws -> Data {
            guard der.distance(from: idx, to: der.endIndex) >= n else { throw KeylandError("RSA DER 截断") }
            let end = der.index(idx, offsetBy: n)
            defer { idx = end }
            return der[idx..<end]
        }
        func len() throws -> Int {
            var b = Int(try byte())
            if b & 0x80 != 0 {
                let count = b & 0x7f
                guard count <= 4 else { throw KeylandError("RSA DER 长度太怪") }
                b = 0
                for _ in 0..<count { b = (b << 8) | Int(try byte()) }
            }
            return b
        }
        func integer() throws -> Data {
            guard try byte() == 0x02 else { throw KeylandError("RSA DER 不是 INTEGER") }
            let v = try take(try len())
            // 去掉符号位补的 0x00，回到正整数的最短表示
            var out = v
            while out.count > 1 && out.first == 0 { out = out.dropFirst() }
            return Data(out)
        }
        guard try byte() == 0x30 else { throw KeylandError("RSA DER 不是 SEQUENCE") }
        _ = try len()
        _ = try integer()   // version (0)
        let n = try integer(), e = try integer(), d = try integer()
        let p = try integer(), q = try integer()
        _ = try integer()   // dp
        _ = try integer()   // dq
        let qInv = try integer()
        return RSAMaterial(n: n, e: e, d: d, p: p, q: q, qInv: qInv)
    }

    /// 三种类型共用的收尾：外面那层 openssh-key-v1 壳 + PEM 头。
    static func wrap(privateSection: Data, pubBlob: Data, comment: String)
        -> (privatePEM: Data, publicLine: String, fingerprint: String) {
        var all = magic + str(Data("none".utf8)) + str(Data("none".utf8)) + str(Data())
        all += u32(1) + str(pubBlob) + str(privateSection)
        let b64 = all.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        let pem = Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
        return (pem, publicKeyLine(blob: pubBlob, comment: comment) ?? "", fingerprintSHA256(blob: pubBlob))
    }

    static func u32(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 4)
    }
    static func str(_ d: Data) -> Data { u32(UInt32(d.count)) + d }

    /// ssh 的 mpint：最短大端正整数表示，高位是 1 就补 0x00。
    static func mpint(_ d: Data) -> Data {
        var v = Data(d)
        while v.count > 1 && v.first == 0 { v = v.dropFirst() }
        if let first = v.first, first & 0x80 != 0 { v = Data([0]) + v }
        return str(v)
    }

    /// 私钥段填充到 8 的倍数：1,2,3,…（255 后回 0）。
    static func pad8(_ sec: Data) -> Data {
        var out = sec
        var pad: UInt8 = 1
        while out.count % 8 != 0 { out.append(pad); pad = pad &+ 1 }
        return out
    }

    /// 把一把 key 写进 `~/.ssh/<name>`（0600）+ `<name>.pub`（0644）。这是"生成完要能直接 ssh 用"
    /// 也是**私钥的唯一出口**。重名先认是不是同一把（内容哈希）：
    /// 同一把 = 幂等成功；**另一把占着名 = conflict（带对方指纹）**，盖不盖由人定（`force` 直接盖）。
    public enum DotSSHOutcome: Sendable, Equatable {
        case installed(path: String, backups: [String]) // backups = 盖之前旧私钥/公钥的 0600 回滚副本
        case alreadyInstalled(path: String)              // 同一把，本来就装着
        case conflict(path: String, occupant: String)    // 另一把 key 占着名（occupant = 对方指纹）
    }

    @discardableResult
    public static func installToDotSSH(name: String, privatePEM: Data, publicLine: String,
                                       force: Bool = false,
                                       home: String = NSHomeDirectory()) throws -> DotSSHOutcome {
        let fm = FileManager.default
        let dir = (home as NSString).appendingPathComponent(".ssh")
        if !fm.fileExists(atPath: dir) {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let keyPath = (dir as NSString).appendingPathComponent(name)
        if fm.fileExists(atPath: keyPath) {
            let existing = (try? Data(contentsOf: URL(fileURLWithPath: keyPath))) ?? Data()
            if sha256hex(existing) == sha256hex(privatePEM) {
                // 同一把：幂等成功。顺手把 .pub 对齐（公钥是公开材料，重写无害）
                try? Data((publicLine + "\n").utf8).write(to: URL(fileURLWithPath: keyPath + ".pub"))
                try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: keyPath + ".pub")
                return .alreadyInstalled(path: keyPath)
            }
            let occupant = (try? SSHKey.parsePrivate(existing))?.fingerprint ?? "认不出的文件"
            guard force else { return .conflict(path: keyPath, occupant: occupant) }
        }
        // 盖另一把 key 之前先备份旧私钥与 .pub（issue #12：换机覆盖后旧服务失联要能回去）。0600 回滚副本。
        var backups: [String] = []
        if fm.fileExists(atPath: keyPath) {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = fmt.string(from: Date())
            for src in [keyPath, keyPath + ".pub"] where fm.fileExists(atPath: src) {
                let bak = src + "." + stamp + ".bak"
                try? fm.copyItem(atPath: src, toPath: bak)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bak)
                if fm.fileExists(atPath: bak) { backups.append(bak) }
            }
        }
        try privatePEM.write(to: URL(fileURLWithPath: keyPath))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
        try Data((publicLine + "\n").utf8).write(to: URL(fileURLWithPath: keyPath + ".pub"))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: keyPath + ".pub")
        return .installed(path: keyPath, backups: backups)
    }
    /// 公钥进 iCloud Drive 的 `keyland/ssh/<name>.pub`（0644）。
    /// 公钥是公开材料，随便进同步盘；**私钥永远不进任何同步盘**（DESIGN §5）。
    /// 云开关（`keyland config cloud`）由调用方把门 —— 这里只管写。
    @discardableResult
    public static func installPublicToICloud(name: String, publicLine: String) throws -> String {
        guard let cloud = BackupStore.cloudDir() else {
            throw KeylandError("这台机器没有 iCloud Drive 容器（登录 iCloud 且开了 iCloud Drive 才有）")
        }
        let dir = cloud.appendingPathComponent("keyland/ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(name + ".pub").path
        try Data((publicLine + "\n").utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        return path
    }

    /// 一把 key 的"已安装副本"（装机落点都查）：`~/.ssh/<name>`（私钥）、`~/.ssh/<name>.pub`、
    /// iCloud 的 `keyland/ssh/<name>.pub`。**用内容哈希认亲**（SHA-256，和指纹同族）：
    /// 只有和库里这份内容一致的才算"我们的副本" —— 用户自己改过的文件永远不碰。
    public struct InstalledCopy: Sendable, Equatable {
        public let path: String
        public let kind: String   // 私钥 ~/.ssh / 公钥 ~/.ssh / 公钥 iCloud
        public let matches: Bool  // 内容一致 = 我们的副本
    }

    public static func installedCopies(name: String, privatePEM: Data, publicLine: String,
                                       home: String = NSHomeDirectory(),
                                       cloudDir: URL? = nil) -> [InstalledCopy] {
        var out: [InstalledCopy] = []
        func add(_ path: String, _ kind: String, matches: Bool) {
            guard FileManager.default.fileExists(atPath: path) else { return }
            out.append(InstalledCopy(path: path, kind: kind, matches: matches))
        }
        let privPath = (home as NSString).appendingPathComponent(".ssh/\(name)")
        if let data = try? Data(contentsOf: URL(fileURLWithPath: privPath)) {
            add(privPath, "私钥 ~/.ssh", matches: sha256hex(data) == sha256hex(privatePEM))
        }
        let pubNorm = publicLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let pubPath = privPath + ".pub"
        if let text = try? String(contentsOfFile: pubPath, encoding: .utf8) {
            add(pubPath, "公钥 ~/.ssh",
                matches: text.trimmingCharacters(in: .whitespacesAndNewlines) == pubNorm)
        }
        let cloudPath = (cloudDir ?? BackupStore.cloudDir())?
            .appendingPathComponent("keyland/ssh/\(name).pub").path
        if let cloudPath, let text = try? String(contentsOfFile: cloudPath, encoding: .utf8) {
            add(cloudPath, "公钥 iCloud",
                matches: text.trimmingCharacters(in: .whitespacesAndNewlines) == pubNorm)
        }
        // 再扫一遍 ~/.ssh：**换过名装的副本**（装机时"换名"那条路）也认得出来 ——
        // 认亲只看内容哈希，不看文件名，删条目时不会漏掉它。
        let sshDir = (home as NSString).appendingPathComponent(".ssh")
        if let kids = try? FileManager.default.contentsOfDirectory(atPath: sshDir) {
            let privHex = sha256hex(privatePEM)
            for kid in kids.sorted() where kid != name && !kid.hasSuffix(".pub") {
                let p = (sshDir as NSString).appendingPathComponent(kid)
                if let d = try? Data(contentsOf: URL(fileURLWithPath: p)), sha256hex(d) == privHex {
                    add(p, "私钥 ~/.ssh（换名装的）", matches: true)
                }
            }
        }
        return out
    }

    static func sha256hex(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// OpenSSH 风格指纹：`SHA256:` + base64(sha256(blob))，去掉 padding（与 `ssh-keygen -lf` 一致）。
    public static func fingerprintSHA256(blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        return "SHA256:" + Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// `ssh-ed25519 AAAAC3Nza... comment` → 公钥 blob（校验用）。
    public static func blob(fromPublicKeyLine line: String) -> Data? {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard parts.count >= 2 else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    public static func publicKeyLine(blob: Data, comment: String = "") -> String? {
        guard var r = Optional(Reader(b: [UInt8](blob))) else { return nil }
        guard let type = try? r.text(), !type.isEmpty else { return nil }
        let b64 = blob.base64EncodedString()
        return comment.isEmpty ? "\(type) \(b64)" : "\(type) \(b64) \(comment)"
    }
}

/// 把公钥装到目标主机（`keyland install ssh --target`）用的远端命令。
///
/// 公钥行是 `类型 base64 comment`，comment 里什么字符都可能出现 —— 不转义就是注入
/// （`keyland install` 会把这行拼进远端 shell）。整行用单引号包住，行里的单引号按
/// shell 规矩拆开重拼。
public enum SSHInstall {
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 幂等：整行比对（`grep -qxF`），装过就不重复写。输出 `already` / `added` 让调用方报人话。
    public static func remoteScript(pubLine: String) -> String {
        let q = shellQuote(pubLine)
        return "umask 077; mkdir -p ~/.ssh && chmod 700 ~/.ssh; "
            + "touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys; "
            + "if grep -qxF \(q) ~/.ssh/authorized_keys; then echo already; "
            + "else printf '%s\\n' \(q) >> ~/.ssh/authorized_keys && echo added; fi"
    }
}
