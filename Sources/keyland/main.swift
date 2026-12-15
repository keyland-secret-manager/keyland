import Foundation
import AppKit
import KeylandCore

// keyland CLI。M0 形态：短命令直接开库干活（agent / HTTP 兼容层是 M2 的事）。
// 进程一进来就把 umask 设成 0077：vault.db、-wal、-shm、导出文件都不该给别人读。
umask(0o077)

/// 跑在 `.app` 里吗（双击、`open`、launchd 起的都是）。`Bundle.main` 会从
/// `Keyland.app/Contents/MacOS/keyland` 往上认到 bundle，所以 launchd 直接指内层二进制也算 ——
/// 这一点要紧：通知授权认的就是 bundle id，`keyland agent install --executable …/Contents/MacOS/keyland`
/// 装的开机启动因此也能发真通知。
let bundled = Bundle.main.bundleIdentifier != nil

/// Finder 双击的那条路（bundle 里零参数）在没人看得见 stderr 的环境里跑 ——
/// 出错必须弹窗说话，否则用户看到的就是"点了没反应"（§6.2 不许静默）。终端里跑同一个
/// 二进制是 tty，照旧只走 stderr，自动化不会被弹窗卡住。
let finderLaunch = bundled && CommandLine.arguments.dropFirst().isEmpty && isatty(STDERR_FILENO) == 0

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("keyland: \(msg)\n".utf8))
    if finderLaunch { alertUser(msg, title: "keyland 起不来") }
    exit(2)
}

/// Finder 双击这条路 stderr 是 /dev/null：不弹窗就等于什么都没发生。
func alertUser(_ msg: String, title: String = "keyland") {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = msg
    a.addButton(withTitle: "好")
    a.runModal()
}

func note(_ msg: String) {
    FileHandle.standardError.write(Data("keyland: \(msg)\n".utf8))
    // 从 Finder 双击起来的进程 stderr 是 /dev/null，那些提示就人间蒸发了。bundle 里额外走一次
    // 统一日志：`log show --predicate 'process == "keyland"' --last 5m` 看得见。
    // 只给 note 加，不给 out 加 —— out 是数据通道，里面可能正是明文值，统一日志别人也读得到。
    if bundled { NSLog("keyland: %@", msg) }
}

func out(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

let boolFlags: Set<String> = ["stdin", "help", "strip-trailing-newline", "force", "ssh-add", "ssh-add-plain",
                              "print-env", "rotate", "send", "with-value", "all", "notify"]

struct ParsedArgs {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var bools: Set<String> = []

    func flag(_ name: String) -> String? { flags[name] }
    func bool(_ name: String) -> Bool { bools.contains(name) }
    func need(_ index: Int, _ what: String) -> String {
        guard positional.count > index else { fail("缺参数：\(what)") }
        return positional[index]
    }
}

func parseArgs(_ args: [String]) -> ParsedArgs {
    var p = ParsedArgs()
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--" {
            p.positional.append(contentsOf: args.suffix(from: i + 1))
            break
        }
        if a.hasPrefix("--") {
            let body = String(a.dropFirst(2))
            if let eq = body.firstIndex(of: "=") {
                p.flags[String(body[..<eq])] = String(body[body.index(after: eq)...])
                i += 1
                continue
            }
            if boolFlags.contains(body) {
                p.bools.insert(body)
                i += 1
                continue
            }
            if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                p.flags[body] = args[i + 1]
                i += 2
                continue
            }
            p.bools.insert(body)
            i += 1
            continue
        }
        p.positional.append(a)
        i += 1
    }
    return p
}

func iso(_ ts: Int) -> String { Util.stamp(ts) }

/// 调用方有没有从外头给值。一个都没给、而 `--format` 又是本地能造的那一类，`add` 就现造一条 ——
/// 这样"生成 + 入库"是一条命令走完的，值不必经过 argv、也不必落终端。
func hasValueSource(_ p: ParsedArgs) -> Bool {
    p.flag("value-from-env") != nil || p.flag("value-from-file") != nil || p.bool("stdin")
}

func readValue(_ p: ParsedArgs) -> Data {
    var data: Data
    if let envName = p.flag("value-from-env") {
        guard let v = ProcessInfo.processInfo.environment[envName] else {
            fail("环境变量 \(envName) 没设")
        }
        data = Data(v.utf8)
    } else if let path = p.flag("value-from-file") {
        let expanded = (path as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: expanded) else {
            fail("读不到文件 \(expanded)")
        }
        data = d
    } else if p.bool("stdin") {
        data = FileHandle.standardInput.readDataToEndOfFile()
        if data.isEmpty { fail("stdin 空；用 printf 'xxx' | keyland add … （echo 会带换行，需要就去掉）") }
    } else {
        fail("得给值：--value-from-env NAME / --value-from-file PATH / --stdin。故意不提供 --value，值不该进 argv")
    }
    if p.bool("strip-trailing-newline"), data.last == 0x0a {
        data.removeLast()
    }
    return data
}

/// 按 `--project` / `--env` 找到那一条，找不到就把话说清楚。`rotate` / `history` / `expires` 共用。
func needItem(_ vault: Vault, _ p: ParsedArgs, name: String) -> Item {
    let found: Item?
    do { found = try vault.item(slug: projectSlug, name: name, environment: p.flag("env")) }
    catch { fail("查 \(name) 失败：\(error)") }
    guard let found else {
        fail("\(projectSlug) 里没有 \(name)（keyland ls 看全列表；同名不同环境用 --env 指定）")
    }
    return found
}

/// 只看调用方**显式**给的口令来源(env / 文件 / stdin),不给就返回 nil —— 不提示、不报错、不读 tty。
/// `restore` 要靠它决定"用户自己给了口令"还是"该去钥匙串里找托管的那条"。
func peekSecretFromArgs(_ p: ParsedArgs, noun: String) -> String? {
    if let envName = p.flag("\(noun)-from-env") {
        guard let v = ProcessInfo.processInfo.environment[envName], !v.isEmpty else {
            fail("环境变量 \(envName) 没设或为空")
        }
        return v
    }
    if let path = p.flag("\(noun)-from-file") {
        let expanded = (path as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: expanded) else { fail("读不到 \(expanded)") }
        var data = d
        if data.last == 0x0a { data.removeLast() }
        return String(decoding: data, as: UTF8.self)
    }
    if p.bool("stdin") {
        let d = FileHandle.standardInput.readDataToEndOfFile()
        if d.isEmpty { fail("stdin 空；printf 'xxx' | keyland … ") }
        var data = d
        if data.last == 0x0a { data.removeLast() }
        return String(decoding: data, as: UTF8.self)
    }
    return nil
}

/// 口令只能从 env / 文件 / stdin / 交互输入进来 —— 故意不提供 `--passphrase`，
/// 口令进 argv 就等于进 `ps` 和其他人的 /proc。
func readSecretFromArgs(_ p: ParsedArgs, noun: String) -> String {
    if let v = peekSecretFromArgs(p, noun: noun) { return v }
    if let s = Util.readSecret(prompt: "\(noun)（不回显）：") { return s }
    fail("得给口令：--\(noun)-from-env V / --\(noun)-from-file P / --stdin，或者在终端里直接敲（不进 argv）")
}

/// 恢复口令也是明文出口:库在就记一行审计(库都还没建就没任何东西可记)。
func recordRecoveryAudit(_ detail: String) {
    guard paths.isInitialized else { return }
    guard let v = try? Vault(paths: paths, keys: keyProvider, bearers: bearerProvider) else { return }
    v.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.recovery, project: nil, item: nil, kind: nil,
                  ok: true, detail: detail)
}

/// ssh.sock 的状态只能问正在跑的 agent（内存里 unlock 过什么只有它知道）
func printSSHStatus() {
    guard AgentService.probeUNIX(paths.sshSocketURL.path) else {
        if FileManager.default.fileExists(atPath: paths.sshSocketURL.path) {
            out("ssh     socket 是残骸（agent 没在听）")
        }
        return
    }
    out("ssh     在听 \(paths.sshSocketURL.path)")
    // 身份状态在自家面（agent.sock）上问；ssh.sock 只会说 agent 协议
    do {
        let reply = try UDSClient.request(socketPath: paths.agentSocketURL.path, method: "GET",
                                         path: "/v1/ssh/identities")
        guard reply.status == 200 else {
            out("        问不到身份：agent 说（\(reply.status)）\(reply.message)")
            return
        }
        let v = try JSON.parse(reply.body)
        var rows: [[String]] = [["条目", "指纹", "状态"]]
        for r in v["identities"]?.arrayValue ?? [] {
            let proj = r["project"]?.stringValue ?? "?"
            let env = r["environment"]?.stringValue ?? "?"
            let nm = r["name"]?.stringValue ?? "?"
            let fp = r["fingerprint"]?.stringValue ?? "?"
            let state = (r["usable"]?.boolValue ?? false) ? "可签" : (r["reason"]?.stringValue ?? "不能签")
            rows.append(["\(proj)/\(env)/\(nm)", fp, state])
        }
        if rows.count > 1 { out(columnar(rows)) }
        if let n = v["ephemeral"]?.intValue, n > 0 { out("        另有 \(n) 条 ssh-add 临时加的（不落库）") }
    } catch {
        out("        问不到身份：\(error)")
    }
}

/// 终端里中日韩与全角标点占两列、组合符号占零列。按 `count` 补空格的话，
/// 中英混排的表（`gen ls`、`audit` 的 detail）就参差不齐。
func displayWidth(_ s: String) -> Int {
    var w = 0
    for u in s.unicodeScalars {
        switch u.value {
        case 0x0300...0x036F, 0x200B: break // 组合重音、零宽空格
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF,
             0x20000...0x2FFFD:
            w += 2
        default: w += 1
        }
    }
    return w
}

func columnar(_ rows: [[String]]) -> String {
    guard let first = rows.first else { return "" }
    var widths = [Int](repeating: 0, count: first.count)
    for r in rows {
        for (i, c) in r.enumerated() where i < widths.count {
            widths[i] = max(widths[i], displayWidth(c))
        }
    }
    return rows.map { r in
        zip(r, widths).enumerated().map { i, pair in
            i == widths.count - 1 ? pair.0 : pair.0 + String(repeating: " ", count: max(0, pair.1 - displayWidth(pair.0)))
        }.joined(separator: "  ")
    }.joined(separator: "\n")
}

func positionalName(fallbackHint: String) -> String {
    if let n = args.flag("name") { return n }
    if args.positional.count > 1 { return args.positional[1] }
    fail("缺 --name（\(fallbackHint)）")
}

func requiredFlag(_ name: String, _ why: String) -> String {
    if let v = args.flag(name) { return v }
    fail("缺 --\(name)：\(why)")
}

/// 跑外部工具，只收 stdout；stdin / stderr 不接管 —— 密码、2FA 的提示要原样出现在终端上
/// （ssh 读口令走 /dev/tty，管道影响不到它）。
func runToolCapturingStdout(_ path: String, _ arguments: [String]) -> (rc: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    let outPipe = Pipe()
    p.standardOutput = outPipe
    do { try p.run() } catch { return (127, "") }
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

@discardableResult
func runTool(_ path: String, _ arguments: [String]) -> (rc: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return (-1, "", "\(path) 起不来：\(error.localizedDescription)")
    }
    p.waitUntilExit()
    let od = outPipe.fileHandleForReading.readDataToEndOfFile()
    let ed = errPipe.fileHandleForReading.readDataToEndOfFile()
    return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: ed, as: UTF8.self))
}

let helpText = """
keyland — macOS 原生 SSH 密钥 / token 保管器

  keyland init                                  建库 + KEK（默认进 Keychain）+ default 项目
  keyland status                                库在哪、KEK 在哪、有多少条
  keyland project add SLUG [--name 名字]         建项目
  keyland project ls                            列项目
  keyland add NAME --project SLUG [--kind token|ssh_key|secret]
            (--value-from-env V | --value-from-file P | --stdin | --format 本地能造的种类) [--comment C] [--type T]
                    [--hint 指纹] [--expires YYYY-MM-DD] [--strip-trailing-newline]
                    --kind ssh_key 会当场解析私钥并自动记 SHA256 指纹（推不出就警告）
                    --format 顺带校验形状（粘贴截断当场报错，--force 才放行）；
                    不给值而该种类本地能造，就现造一条存进去（值不落 argv 也不打屏）
  keyland ls [--project SLUG] [--env ENV] [--kind K]   列条目（不解密，只显示指纹/长度）
  keyland add NAME --env ENV                     存进某个环境（默认 dev）
  keyland get NAME [--project SLUG] [--env ENV] [--out PATH] 取明文（stdout 原样字节，不加换行）
  keyland rm NAME [--project SLUG] [--kind K]   删
  keyland set NAME (--stdin | --value-from-env V | --value-from-file P) [--format TYPE] [--hint H]
                                                 把新值盖到已有条目上（add 拒绝重名是故意的）；
                                                 旧值进 item_history，--format 顺手校验形状，提示字段跟着换
  keyland export ssh --name NAME [--icloud] [--dest PATH|目录] [--force] [--ssh-add|--ssh-add-plain]
                                                导出私钥（0600）+ 跟着写一份 <dest>.pub（0644）；
                                                --dest 给目录就写进 <目录>/<条目名>；
                                                --icloud 只把公钥写进 iCloud Drive 的 keyland/ssh/（私钥不进同步盘）
  keyland export public --name NAME [--comment C]  公钥行（ssh-ed25519 …）打到 stdout
  keyland install ssh --name NAME --target user@host [--port N] [--comment C] [--dry-run]
                                                把公钥装到目标主机的 authorized_keys（整行去重，装过不重复写）；
                                                私钥不出本机，连接走这台机器的 ssh（agent 就是 keyland）
  keyland verify ssh --name NAME --pub PATH     拿 OpenSSH 自己算的公钥对指纹
  keyland audit [--limit N]                     谁在什么时候取过什么
  keyland serve [--port N] [--tick 30] [--log-file PATH]
                                                前台起 agent：127.0.0.1 上的 Infisical 兼容只读面 + agent.sock + ssh.sock
                                                --log-file 把 stdout/stderr 换到那个文件并按大小轮转（launchd 用的就是这条；
                                                不给就照旧打终端）
  keyland url [--print-env]                      agent 地址（--print-env 连 export 行一起打，能直接 eval）
  keyland token [--rotate]                       HTTP bearer
  keyland agent install|uninstall|status          开机自启（~/Library/LaunchAgents/com.keyland.agent.plist）
  keyland ssh-sock [--print-env]                 OpenSSH agent 的 socket 路径（eval 那行能直接设 SSH_AUTH_SOCK）
  keyland unlock NAME [--project SLUG] [--env ENV] [--ttl 秒]
                    (--passphrase-from-env V | --passphrase-from-file P | --stdin | 交互输入)
                                                 有口令的 ssh key 得先解锁，agent 才会把它列给 ssh
  keyland lock NAME [--project SLUG] [--env ENV]  立刻收回内存里的签名材料
  keyland backup [--out PATH] [--force] [--cloud] [--keep 14] [--cloud-keep 7]
                    [--recovery NAME] [--no-keychain | --icloud-sync]
                    [--from-kek | --gen-passphrase | --passphrase-from-file P | --stdin]
                                                 整库加密备份成 .klb;口令走 PBKDF2-HMAC-SHA512 60 万轮
  keyland restore FILE [--merge | --replace] [--dry-run] [--yes]
                    [--recovery NAME]
                    [--passphrase-from-file P | --passphrase-from-env V | --stdin]
                                                 从 .klb 恢复;先全量校验再写库,动手前自己留一份 pre-restore
  keyland sync [status|push|pull]                 多设备同步：以备份为单位（.klb），不搬 SQLite
                    push [--from-kek | --gen-passphrase | --passphrase-from-file P | --stdin]
                         [--recovery NAME] [--icloud-sync] [--no-keychain] [--keep N] [--cloud-keep N]
                    pull [--file PATH] [--dry-run] [--from-kek | --recovery NAME | --passphrase-from-file P | --stdin]
                                                 push = 出一份快照拷去 iCloud 的 keyland/（手动跑，要口令）；
                                                 pull = 云端最新那份 merge 进本地（同名同值跳过、
                                                 值不同记冲突且本地赢、新条目写入）
  keyland recovery [ls | show NAME | rm NAME]     本机托管的恢复口令(默认 ls)

菜单与到期：
  keyland ui run [--copy-ttl 15] [--port N] [--tick 30] [--log-file PATH]
                                                菜单栏(列表/搜索/复制)+ 就地起 agent：它就是 serve 的宿主
  keyland ui notify [--send]                    通知为什么没来：有没有 bundle、系统认不认这个 bundle id、
                                                授权到哪一步、横幅与声音怎么设的。--send 发一条真通知。
                                                只有打包后的 app 里那份可执行文件问得出（终端里那个没 bundle）
  keyland ui dump [--json] [--query Q] [--now TS] [--ssh]
                                                菜单栏的 view-model，没 GUI 也能看；CI 靠它验收
  keyland ui smoke [--open] [--query Q] [--click NAME] [--print-menu]
                   [--stay N] [--copy-ttl S] [--port N]
                                                渲染层的验收口：填搜索框、弹菜单、点一行都脚本化，
                                                菜单打成文本，剪贴板与审计留给外面的命令去查。
                                                --open 才真弹菜单（--stay 秒后自己收，默认 2，
                                                那段时间是给截图用的）；--click 只触发那一行的动作，
                                                要弹开着点就 --open --click 一起给

定期 job（没有队列，就一张 job 表；serve / ui run 里那个 tick 跑的是这两个）：
  keyland jobs ls [--now TS]                    排期、试了几次、上次失败的原因
  keyland jobs run [--now TS]                   把到点的 job 立刻跑一遍。到期提醒在命令行这一侧是
                                                打印出来的（真通知要跑打包好的 Keyland.app）；
                                                到期扫描 6 小时一轮、备份清理一周一轮，
                                                7 天 / 1 天 / 已过期 三档各提醒一次，不刷屏

token 的形状、生成与轮换：
  keyland gen ls                                有哪些种类、谁能造、各是干什么的
  keyland gen TYPE [--count N]                  现造一条打到 stdout（provider 签发的会拒绝并说明为什么）
  keyland rotate NAME [--format TYPE]           换一条新的盖上（旧值进 item_history；只允许本地能造的那几类）
  keyland history NAME [--env ENV]              这一条被换下来过哪些版本（版本、时间、原因；值不外泄）
  keyland expires NAME --expires YYYY-MM-DD | --clear
                                                改到期时间（到期提醒按新时间重新发一遍）

插件（外部脚本挂进来：申请/续期的步骤、健康检查；写法见 docs/plugins.md）：
  keyland plugin ls                              装了哪些、各管什么种类、能不能跑（问题当场列出来）
  keyland plugin check [NAME]                    逐条验 manifest 与脚本形态，坏了就报是哪条
  keyland plugin steps [NAME] [--format TYPE] [--reason R] [--with-value]
                                                申请/续期的步骤；没装插件就是默认步骤（说去哪儿 + 要人贴）。
                                                明文默认不递出去：插件要值得 manifest 里声明 + 这里 --with-value
  keyland plugin health [--name N] [--notify] [--with-value]
                                                跑插件的健康检查（不给 --name 就整库）；
                                                --notify 把 warn/error 走通知（命令行这一侧 = 打印）
  keyland plugin call NAME HOOK [--name N] [--with-value] [--reason R]
                                                直接调一个钩子，响应原样打出来（写插件时调试用）

开关与更新（都存在库的 meta 里，跟着 KEYLAND_HOME 走；缺省都是开）：
  keyland config                              看三个开关现在是什么
  keyland config menu-bar on|off              .app 起来时要不要菜单栏图标（关了就只跑 agent）
  keyland config cloud on|off                 允不允许往 iCloud 放东西（sync push / backup --cloud / export --icloud）
  keyland config update-auto on|off           有新版就自己装好重启（关了就只通知，手动 keyland update）
  keyland update [--check] [--app PATH]       问 GitHub 有没有新版；不给 --check 就查完就装
                                                （下 zip → 对 SHA256 → 换包 → 重启；定期 job 每天也查，
                                                update-auto 开着就自己装，同一版不刷屏）
  keyland link [PATH] [--force]               把自己软链到 PATH（默认 ~/.local/bin/keyland）——
                                                一个 .app 就够了，CLI 就用 app 里那份

给模型与 MCP 客户端用：
  keyland mcp [--allow-reveal]                   stdio 上的 MCP 服务（一行一条 JSON-RPC，客户端拉起子进程）
                                                默认只给指纹、字节数与元数据；明文出口 item_get 是关的，
                                                开了 --allow-reveal 才给 —— 值进了对话就可能随提示送出这台机器
  keyland mcp --print-config                     打一段能直接贴进客户端的 mcpServers 配置（绝对路径与 env 都填好）

当 OpenSSH 的 agent 用（库里 kind=ssh_key 的 ed25519 条目）：
  keyland serve &                                 # 或 keyland agent install
  eval "$(keyland ssh-sock --print-env)"          # 设 SSH_AUTH_SOCK
  ssh-add -l                                      # 看 agent 里有哪些身份
  ssh -T git@localhost                            # 签名走 agent，~/.ssh 里不落私钥
  有口令的 key 默认不出现：keyland unlock NAME 之后才会被列出来

接官方 infisical CLI（0.45.19 实测，只读）：
  keyland serve &
  eval "$(keyland url --print-env)"
  infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev --format=json
  infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev -- printenv GITHUB_TOKEN
  注意 -o 是"输出到文件"，--format 才是格式
  keyland version

环境变量：KEYLAND_HOME 换数据目录；KEYLAND_INSECURE_KEK_FILE 把 KEK 存文件（仅开发）。
"""

// 双击 .app 时 LaunchServices 不传子命令，`CommandLine.arguments` 就只有可执行文件自己。
// 裸二进制里"没参数"= 打帮助；bundle 里什么都不做会让人以为程序坏了 —— 双击的意义就是
// "把 agent 和菜单栏起起来"。认 bundle 而不是认某个旗，这样 `open`、Finder、launchd 行为一致。
let argv: [String]
if CommandLine.arguments.dropFirst().isEmpty, bundled {
    argv = ["ui", "run"]
} else {
    argv = Array(CommandLine.arguments.dropFirst())
}
let command = argv.first ?? "help"
let args = parseArgs(Array(argv.dropFirst()))
let paths = VaultPaths.resolve()
let keyProvider = KeyProviders.fromEnvironment(dataDir: paths.dir)
let bearerProvider = Bearers.fromEnvironment(dataDir: paths.dir)
if let w = keyProvider.warning { note("警告：\(w)") }

/// Finder 双击的第一跑：没建库就问一句"现在建库"，不闷头退出（退出在 Finder 里看起来就是
/// "没反应"）。三步和 `keyland init` 一模一样（KEK、default 项目、bearer），只是输出变弹窗。
func firstRunFromFinder() {
    guard finderLaunch, !paths.isInitialized else { return }
    let a = NSAlert()
    a.messageText = "keyland 还没建库"
    a.informativeText = "这台机器上第一次跑。点「现在建库并继续」就地建库（主密钥进登录钥匙串）并打开菜单栏；"
        + "也可以自己在终端跑：keyland init。\n\n"
        + "提示：图标在屏幕右上角的菜单栏里；刘海屏上图标多了会被挤进 « 后面。"
    a.addButton(withTitle: "现在建库并继续")
    a.addButton(withTitle: "退出")
    guard a.runModal() == .alertFirstButtonReturn else { exit(0) }
    do {
        let vault = try Vault(paths: paths, keys: keyProvider, bearers: bearerProvider)
        try vault.ensureKEK()
        guard (try? vault.ensureProject(slug: "default")) != nil else {
            throw KeylandError("建 default 项目失败（库能打开但写不进去？）")
        }
        _ = try vault.ensureAPIBearer()
        note("建库好了：\(paths.dbPath)")
    } catch {
        alertUser("建库没成功：\(error)", title: "keyland 建库失败")
        exit(2)
    }
}

func openVault() -> Vault {
    // status 自己先判过未建库，不会走到这（见 case "status"）。
    if command != "init", !paths.isInitialized {
        fail("\(paths.dir.path) 还没建库，先跑：keyland init")
    }
    do {
        return try Vault(paths: paths, keys: keyProvider, bearers: bearerProvider)
    } catch let e as KeylandError {
        fail(e.message)
    } catch {
        fail("\(error)")
    }
}

let projectSlug = args.flag("project") ?? "default"

/// flock 的 fd。纯裸 fd，Swift 不会替我们关，进程活着锁就在；留着只为看得明白。
private var agentLockFD: Int32 = -1

/// `serve` 的启动顺序，`ui run` 也走它 —— §2 说 ".app 就是 serve 的宿主"，两种模式共用一份
/// 装配代码，省得以后只改一边（比如多开一条 socket）留下另一种模式不知道。
/// 返回 nil = 这个数据目录已经有 agent 在跑（锁没抢到），调用方自己决定怎么说。
func startRuntime(portFlag: String?) -> (vault: Vault, keyring: VaultKeyring, service: AgentService, jobs: JobRunner)? {
    let vault = openVault()
    let bearer: String
    do {
        bearer = try vault.ensureAPIBearer()
    } catch let e as KeylandError {
        fail("API bearer 拿不到：\(e.message)（跑一次 keyland init）")
    } catch {
        fail("API bearer 拿不到：\(error)")
    }
    let port = UInt16(portFlag ?? "0") ?? 0
    guard portFlag == nil || port != 0 else { fail("--port 得是 1-65535") }

    // 同一数据目录只允许一个 agent；flock 挂在 fd 上，进程死了锁自己没
    let lockFD = open(paths.lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lockFD >= 0 else { fail("开 \(paths.lockURL.path) 失败：\(String(cString: strerror(errno)))") }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.lockURL.path)
    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return nil }
    agentLockFD = lockFD
    do { try paths.ensure() }
    catch let e as KeylandError { fail(e.message) }
    catch { fail("建数据目录失败：\(error)") }

    // 钥匙环是 ssh.sock 与自家面共用的：解锁一次，两边都看得见
    let keyring = VaultKeyring(vault: vault)
    keyring.onNote = { note($0) }
    let router = AgentRouter(vault: vault, bearer: bearer, keyring: keyring, notifyStatus: {
        // 通知授权状态探针（issue #6）：CenterNotifier.line 是异步回调，这里同步等 2 秒兜底
        let sem = DispatchSemaphore(value: 0)
        var text = "未知"
        CenterNotifier.line { t in text = t; sem.signal() }
        _ = sem.wait(timeout: .now() + .seconds(2))
        return text
    }, loginItem: LoginItems.fromEnvironment())
    let config = AgentService.Config(port: port, socketPath: paths.agentSocketURL.path,
                                     portFilePath: paths.portURL.path, lockPath: paths.lockURL.path,
                                     sshSocketPath: paths.sshSocketURL.path)
    let service: AgentService
    do {
        service = try AgentService(router: router, config: config, keyring: keyring)
    } catch let e as KeylandError {
        fail(e.message)
    } catch {
        fail("起监听失败：\(error)")
    }
    service.onLog = { note($0) }
    // 定期 job 的执行器。通知中心在没有 bundle id 的进程里用不了（§6.2），那种情况下退到
    // 打印 —— launchd 跑的话就落在 agent.log 里，不是静默丢掉。
    let notifier: any Notifier = CenterNotifier.available ? CenterNotifier() : PrintNotifier()
    let jobs = JobRunner(vault: vault,
                         backups: BackupStore(paths: paths, installTag: vault.installId ?? ""),
                         notifier: notifier,
                         log: { note($0) },
                         plugins: Plugins.discover(paths: paths))
    return (vault, keyring, service, jobs)
}

/// `--tick` 的读法：默认 30 秒（§2），下限 1 秒是给验收用的（等半分钟才能证明 tick 会跑，
/// 那条验收就没人跑）。
private func tickSeconds(_ raw: String?) -> Int {
    guard let raw else { return 30 }
    guard let n = Int(raw), n >= 1 else { fail("--tick 要的是秒数（至少 1）") }
    return n
}

/// `--log-file`（launchd 那条路用）：把 fd 1/2 换到日志文件。不给这个开关就照旧打终端 ——
/// 把前台进程的输出偷偷搬进文件，比不打还烦人。返回路径是给 tick 轮转用的。
private func attachLogFile(_ raw: String?) -> String? {
    guard let path = raw else { return nil }
    do { try AgentLog.start(path: path) }
    catch let e as AgentLog.Failure { fail(e.description) }
    catch { fail("日志文件起不来：\(error)") }
    return path
}

/// 定时器必须有个长命的东西拿着：`DispatchSource` 一出作用域就被释放（§14 M2 里信号源
/// 踩过同一个坑，那次的后果是 `kill -TERM` 都弄不死 agent）。
private var jobTimer: DispatchSourceTimer?

/// 给常驻进程装 job 的 tick。跑 job 这件事必须挪到 agent 那条串行队列上 —— `Vault`
/// 不加锁（§6.2），两个线程同时摸它是会出事的。
/// `logPath` 给了就顺手在这个 tick 里轮转日志：长期打日志的就是这个进程，而定时器已经在了。
private func attachJobTick(_ runner: JobRunner, service: AgentService, interval: Int, logPath: String? = nil) {
    let src = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    // 第一次不立刻跑：起进程的时候 agent 自己那摊事更要紧
    src.schedule(deadline: .now() + Double(interval), repeating: Double(interval), leeway: .seconds(2))
    src.setEventHandler {
        do { _ = try service.onWork { try runner.tick() } }
        catch { note("job 这一轮没跑成：\(error)") }
        if let logPath {
            do {
                if try AgentLog.rotateIfNeeded(path: logPath) {
                    note("日志过 1 MiB 了，旧的挪到 \(logPath)\(AgentLog.rotatedSuffix)")
                }
            } catch { note("日志没轮转：\(error)") }
        }
    }
    src.resume()
    jobTimer = src
}

private func detachJobTick() {
    jobTimer?.cancel()
    jobTimer = nil
}

/// 子命令都在这下面跑；顶层兜住抛出的错误，别把 Swift 的 fatal error 甩给用户看。
func dispatch() throws {
    // 多余的位置参数不该被静悄悄忽略：`add ssh X` 会默默存出一个名叫 "ssh" 的条目。
    let maxPositional = ["export": 2, "verify": 2, "project": 2, "backup": 0, "recovery": 2, "mcp": 0, "plugin": 2, "install": 2, "config": 2, "import": 2][command] ?? 1
    if args.positional.count > maxPositional {
        fail("\(command) 最多 \(maxPositional) 个位置参数，多出来的是「\(args.positional[maxPositional])」（名字用位置参数，其余走 --kind/--name/--value-from-*）")
    }

    switch command {
    case "help", "-h", "--help":
        out(helpText)

    case "version", "--version":
        out("keyland \(AgentRouter.version) (schema \(Vault.schemaVersion))")

    case "init":
        let vault = openVault()
        do {
            try vault.ensureKEK()
        } catch let e as KeylandError {
            fail("KEK 没能落到 \(vault.kekSource)：\(e.message)")
        } catch {
            fail("KEK 没能落到 \(vault.kekSource)：\(error)")
        }
        if (try? vault.ensureProject(slug: "default")) == nil {
            fail("建 default 项目失败（库能打开但写不进去？）")
        }
        // bearer 是 HTTP 面的唯一凭据，init 就建好，省得用户第一次 serve 时才发现没钥匙串权限
        do {
            _ = try vault.ensureAPIBearer()
        } catch let e as KeylandError {
            fail("API bearer 存不进钥匙串：\(e.message)")
        } catch {
            fail("API bearer 存不进钥匙串：\(error)")
        }
        out("数据目录 \(paths.dir.path)")
        out("库      \(paths.dbPath)")
        out("KEK     \(vault.kekSource)")
        out("bearer  \(vault.bearerSource)（HTTP 面的凭据，keyland token 看）")
        out("install \(vault.installId ?? "?")")
        out("下一步：printf 'ghp_xxx' | keyland add GITHUB_TOKEN --stdin；keyland serve")

    case "status":
        // status 是只读诊断。Vault 一构造就 migrate（建表 + WAL），所以没建库时
        // 必须先判断再打印，否则"未建库"这行是自己骗自己。
        if !paths.isInitialized {
            out("数据目录 \(paths.dir.path)  （未建库）")
            out("KEK     \(keyProvider.description)")
            fail("\(paths.dir.path) 还没建库，先跑：keyland init")
        }
        let vault = openVault()
        out("数据目录 \(paths.dir.path)  （已建库）")
        out("KEK     \(vault.kekSource)")
        out("install \(vault.installId ?? "?")")
        out("条目    \(try vault.itemCount())")
        for row in try vault.countsByKind() { out("  \(row.kind)  \(row.count)") }
        var envs: [String] = []
        for row in try vault.countsByEnvironment() { envs.append("\(row.environment)=\(row.count)") }
        if !envs.isEmpty { out("环境    \(envs.joined(separator: " "))") }
        if let port = (try? vault.agentPort()) ?? nil, AgentService.probeTCP(port: port) {
            out("agent   在跑 http://127.0.0.1:\(port)（UDS \(paths.agentSocketURL.path)）")
        } else if let port = (try? vault.agentPort()) ?? nil {
            out("agent   没在跑（port 文件还写着 \(port)，是残骸）")
        } else {
            out("agent   没在跑（keyland serve）")
        }
        printSSHStatus()

    case "serve", "agent":
        // keyland agent serve / keyland serve —— 前台常驻，Ctrl-C 收
        let sub = command == "agent" ? (args.positional.first ?? "serve") : "serve"
        if sub != "serve" {
            do {
                switch sub {
                case "status":
                    out(try LaunchAgent.status(paths: paths))
                case "install":
                    // launchd 起的进程 cwd/HOME 都不一样，路径必须写死成现在这个
                    let exe = args.flag("executable") ?? CommandLine.arguments[0]
                    // launchd 起的进程看不到你的 shell env，KEK/bearer 的来源必须原样带过去，
                    // 不然装完的 agent 会去开一个空 Keychain
                    var env: [String: String] = [:]
                    for key in ["KEYLAND_HOME", "KEYLAND_INSECURE_KEK_FILE"] {
                        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { env[key] = v }
                    }
                    out(try LaunchAgent.install(paths: paths, executable: exe, environment: env))
                case "uninstall":
                    out(try LaunchAgent.uninstall(paths: paths))
                default:
                    fail("agent 子命令不认识：\(sub)（serve / install / uninstall / status）")
                }
            } catch let e as LaunchAgent.Error {
                fail(e.message)
            } catch let e as KeylandError {
                fail(e.message)
            }
            break
        }
        // 日志接管要赶在第一条打印之前：KEK 来源那类警告也该进文件（launchd 下没人看终端）
        let logPath = attachLogFile(args.flag("log-file"))
        guard let rt = startRuntime(portFlag: args.flag("port")) else {
            fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）；先 keyland agent status")
        }
        let service = rt.service
        out("keyland agent 起在 http://127.0.0.1:\(service.boundPort)（UDS \(paths.agentSocketURL.path)）")
        out("Infisical 兼容面：--domain http://127.0.0.1:\(service.boundPort) + INFISICAL_TOKEN=keyland token")
        out("OpenSSH agent：eval \"$(keyland ssh-sock --print-env)\"  （只签 ed25519；带口令的先 keyland unlock）")
        out("Ctrl-C 停")
        let tick = tickSeconds(args.flag("tick"))
        try service.onWork { try rt.jobs.prepare() }
        attachJobTick(rt.jobs, service: service, interval: tick, logPath: logPath)
        out("定期 job：每 \(tick) 秒扫一次 job 表（到期提醒 / 备份清理），排期看 keyland jobs ls")
        // Ctrl-C / kill / launchd bootout 都得走 stop()：撤 socket 与 port 文件，别留下没人听的 socket
        service.handleSignals()
        service.run()
        detachJobTick()
        service.stop() // 可能是信号线程先起的头，这里等它把 socket 与 port 文件收干净
        out("停了")

    case "url":
        let vault = openVault()
        let asEnv = args.bool("print-env")
        // port 文件可能是残骸（agent 被 kill -9），所以必须探活再报地址
        guard let port = (try? vault.agentPort()) ?? nil, port > 0 else {
            if !asEnv { out("(agent 没在跑：keyland serve)") }
            fail("agent 没在跑，先 keyland serve")
        }
        guard AgentService.probeTCP(port: port) else {
            if !asEnv { out("(port 文件说该在 127.0.0.1:\(port)，但连不上 —— agent 掉了，那是残骸)") }
            fail("127.0.0.1:\(port) 连不上，agent 掉了（重跑 keyland serve）")
        }
        if asEnv {
            // `eval "$(keyland url --print-env)"` 是这个模式唯一的用法：只能打 export 行。
            // 多打一行裸 URL 就会被 zsh 当命令执行（"... is a virtual file"），
            // 括号提示语同理会把 eval 打成语法错误 —— 所以失败路径一律走 fail（stderr）。
            guard let bearer = try? vault.apiBearer(), bearer.isEmpty == false else {
                fail("port 文件说 agent 在 \(port)，但钥匙串里没有 bearer（跑 keyland init）")
            }
            out("export INFISICAL_URL_NO_UPDATE=http://127.0.0.1:\(port)/api")
            out("export INFISICAL_TOKEN=\(bearer)")
        } else {
            out("http://127.0.0.1:\(port)")
        }

    case "token":
        let vault = openVault()
        do {
            let bearer: String
            if args.bool("rotate") {
                bearer = try vault.rotateAPIBearer()
                note("换了把新的 bearer；老的立刻失效，正在跑的 agent 要重启才认新的")
            } else if let existing = try vault.apiBearer() {
                bearer = existing
            } else {
                fail("还没有 bearer：跑 keyland init，或 keyland token --rotate 现生成一把")
            }
            out(bearer)
        } catch let e as KeylandError {
            fail(e.message)
        }

    case "project":
        let sub = args.need(0, "project 子命令：add / ls")
        let vault = openVault()
        switch sub {
        case "add":
            let slug = args.need(1, "SLUG")
            let p = try vault.ensureProject(slug: slug, name: args.flag("name"))
            out("\(p.slug)\t\(p.name)\t\(p.id)")
        case "ls":
            let ps = try vault.allProjects()
            let rows: [[String]] = [["SLUG", "NAME", "ID"]] + ps.map { [$0.slug, $0.name, $0.id] }
            out(columnar(rows))
        default:
            fail("project 子命令不认识：\(sub)")
        }

    case "add":
        let kindRaw = args.flag("kind") ?? "token"
        guard let kind = ItemKind(rawValue: kindRaw) else {
            fail("kind 只能是 \(ItemKind.allCases.map { $0.rawValue }.joined(separator: "/"))")
        }
        // 留空名字：ssh_key 用 OpenSSH 默认文件名（id_ed25519/id_ecdsa/id_rsa，重名加 _2）—— issue #8
        let name: String
        if let n = args.positional.first, !n.isEmpty {
            name = n
        } else if kind == .sshKey {
            let type = SSHKey.KeyType(rawValue: args.flag("type") ?? "ed25519") ?? .ed25519
            let existing = (try? openVault().items(slug: projectSlug,
                                                   environment: args.flag("env") ?? Environment.default)) ?? []
            name = SSHKey.uniqueName(SSHKey.defaultName(for: type)) { n in existing.contains { $0.name == n } }
            note("没给名字，用 OpenSSH 默认名：\(name)")
        } else {
            fail("要条目名（ssh_key 可以留空，自动用 OpenSSH 默认名）")
        }
        // --format 有两种用法：值从外头来时校验形状（粘贴截断当场就报错），
        // 没给值而该种类本地能造时现造一条。
        let format: TokenFormat?
        if let raw = args.flag("format") {
            guard let found = Tokens.find(raw) else { fail("--format 不认识：\(raw)（keyland gen ls 看有哪些）") }
            format = found
        } else {
            format = nil
        }
        let value: Data
        var generated = false
        if hasValueSource(args) {
            value = readValue(args)
        } else if let f = format {
            guard f.make != nil else {
                fail("\(f.label) 是\(f.issuer.label)，本地造不出来。把现成的那条粘进来："
                     + "printf '…' | keyland add \(name) --format \(f.id) --stdin")
            }
            do { value = Data(try Tokens.generate(as: f.id).utf8) }
            catch let e as RotationError { fail(e.description) }
            generated = true
        } else if kind == .sshKey {
            // 不给值就现造一把 —— "创建 SSH"的主路；`--type` 选类型，`--comment` 写进 key 注释
            let typeRaw = args.flag("type") ?? "ed25519"
            guard let type = SSHKey.KeyType(rawValue: typeRaw) else {
                fail("type 只认 \(SSHKey.KeyType.allCases.map { $0.rawValue }.joined(separator: "/"))")
            }
            let made: (privatePEM: Data, publicLine: String, fingerprint: String)
            do { made = try SSHKey.generate(type, comment: args.flag("comment") ?? "keyland \(name)") }
            catch { fail("造 key 失败：\(error)") }
            value = made.privatePEM
            generated = true
            note("造好了：\(made.fingerprint)")
            note("公钥：\(made.publicLine)")
        } else {
            fail("得给值：--value-from-env NAME / --value-from-file PATH / --stdin，"
                 + "或者 --format 一个本地能造的种类（keyland gen ls）")
        }
        var hint = args.flag("hint")
        let text = String(bytes: value, encoding: .utf8)
        if let f = format {
            guard let text else { fail("\(f.label) 得是 UTF-8 文本，这条不是") }
            if let problem = f.check(text) {
                if generated { fail("内部错误：刚造出来的值形状对不上：\(problem)") }
                if args.bool("force") {
                    note("形状对不上，你说 --force 就照存：\(problem)")
                } else {
                    fail("\(f.label) 形状对不上：\(problem)\n  确认这条就是要存的那条，就加 --force")
                }
            }
            if hint == nil { hint = f.hint(text) }
        } else if kind != .sshKey, !generated, let text, let guess = Tokens.infer(text) {
            // 认得出来就顺手填提示字段，但要说清是"认出来的"而不是用户给的
            if hint == nil { hint = guess.hint(text) }
            note("形状像是 \(guess.id)（\(guess.issuer.label)），提示字段填 \(hint ?? "-")；不对就 --hint 自己写或 --format 指定")
        }
        if kind == .sshKey {
            let parsed: ParsedSSHKey
            do {
                parsed = try SSHKey.parsePrivate(value)
            } catch let e as KeylandError {
                fail(e.message)
            } catch {
                fail("私钥解析失败：\(error)")
            }
            if parsed.format == .pem {
                note("警告：老式 PEM 私钥，离线推不出公钥指纹；存下后用 keyland verify ssh --pub 对一下")
            } else if parsed.isEncrypted {
                note("提示：这把 key 自带口令（\(parsed.kdfName)/\(parsed.cipherName)），agent 默认不把它列给 ssh；要用就跑 keyland unlock \(name)")
            }
            if hint == nil { hint = parsed.fingerprint }
            out("私钥：\(parsed.keyType ?? "类型未知") \(parsed.format.rawValue) \(parsed.isEncrypted ? "带口令 " : "")\(hint ?? "无指纹")")
        }
        let vault = openVault()
        var expires: Int?
        if let e = args.flag("expires") {
            guard let ts = Util.parseLocalDate(e) else { fail("--expires 要 YYYY-MM-DD，例 2027-01-31") }
            expires = ts
        }
        let environment = args.flag("env") ?? Environment.default
        guard Environment.valid(environment) else { fail("--env 只能是 1-32 个小写字母/数字/_/-：\(environment)") }
        let item = try vault.addItem(slug: projectSlug, kind: kind, name: name, value: value, hint: hint,
                                     expiresAt: expires, environment: environment, actor: "cli:uid\(getuid())")
        out("已存 \(item.projectSlug)/\(item.environment)/\(item.kind.rawValue)/\(item.name) v\(item.version)（\(value.count) B）")
        if generated {
            out("  值是现造的，没打在这儿（打了就进终端回滚与 shell history）：keyland get \(name)")
        }

    case "ls":
        let vault = openVault()
        let kind: ItemKind?
        if let k = args.flag("kind") {
            guard let parsed = ItemKind(rawValue: k) else { fail("kind 不认识：\(k)") }
            kind = parsed
        } else {
            kind = nil
        }
        let items = try vault.items(slug: args.flag("project"), kind: kind, environment: args.flag("env"))
        var rows = [["KIND", "PROJECT", "ENV", "NAME", "HINT", "SIZE", "UPDATED"]]
        for it in items {
            let hint = it.publicHint ?? "-"
            let suffix = (it.expiresAt.map { $0 < Int(Date().timeIntervalSince1970) ? " EXPIRED" : " exp \(iso($0))" }) ?? ""
            rows.append([it.kind.rawValue, it.projectSlug, it.environment, it.name, hint,
                         "\(it.valueByteCount) B\(suffix)", iso(it.updatedAt)])
        }
        out(columnar(rows))

    case "get":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let environment = args.flag("env")
        guard let item = try vault.item(slug: projectSlug, name: name, environment: environment) else {
            fail("\(projectSlug) 里没有 \(name)（keyland ls 看全列表；同名不同环境用 --env 指定）")
        }
        let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        if let dest = args.flag("out") {
            let expanded = (dest as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.createFile(atPath: expanded, contents: value, attributes: [.posixPermissions: 0o600]) else {
                fail("写 \(expanded) 失败（已存在就先删，故意不覆盖）")
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            out("写了 \(expanded)（0600，\(value.count) B）")
        } else {
            FileHandle.standardOutput.write(value)
        }

    case "import":
        // 导入本机已有私钥（issue #8）：ssh = 单文件/粘贴；ssh-dir = 扫目录整批。
        // 名字缺省 = 文件名（重名自动加 _2）；同内容重导 = 幂等跳过。
        let sub = args.need(0, "import 子命令：ssh / ssh-dir")
        let vault = openVault()
        let env = args.flag("env") ?? Environment.default
        func importOne(name: String, value: Data) throws {
            let parsed = try SSHKey.parsePrivate(value)
            let existing = try vault.items(slug: projectSlug, environment: env)
            if let hit = existing.first(where: { $0.name == name }), (try vault.plaintext(of: hit)) == value {
                note("已收过（同一把）：\(name)")
                return
            }
            let finalName = SSHKey.uniqueName(name) { n in existing.contains { $0.name == n } }
            let item = try vault.addItem(slug: projectSlug, kind: .sshKey, name: finalName, value: value,
                                         hint: parsed.fingerprint, environment: env,
                                         actor: "cli:uid\(getuid())")
            out("收了 \(item.projectSlug)/\(env)/\(item.name)  \(parsed.fingerprint ?? "")")
        }
        switch sub {
        case "ssh-dir":
            let dir = ((Array(args.positional.dropFirst()).first ?? "~/.ssh") as NSString).expandingTildeInPath
            let kids = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
            var count = 0
            for kid in kids where !kid.hasSuffix(".pub") {
                let p = (dir as NSString).appendingPathComponent(kid)
                guard let value = try? Data(contentsOf: URL(fileURLWithPath: p)), !value.isEmpty,
                      (try? SSHKey.parsePrivate(value)) != nil else { continue }
                try importOne(name: kid, value: value)
                count += 1
            }
            if count == 0 { out("\(dir) 里没认出 openssh 私钥（.pub 跳过，老式 PEM 也不收）") }
        case "ssh":
            let value: Data
            if let f = args.flag("file") {
                value = try Data(contentsOf: URL(fileURLWithPath: (f as NSString).expandingTildeInPath))
            } else {
                value = readValue(args)
            }
            let base = args.flag("name")
                ?? ((args.flag("file") ?? "id_imported") as NSString).lastPathComponent
            try importOne(name: base, value: value)
        default:
            fail("import 子命令不认识：\(sub)（ssh / ssh-dir）")
        }

    case "rm":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let kind: ItemKind?
        if let k = args.flag("kind") {
            guard let parsed = ItemKind(rawValue: k) else { fail("kind 不认识：\(k)") }
            kind = parsed
        } else {
            kind = nil
        }
        guard let item = try vault.item(slug: projectSlug, name: name, kind: kind, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 \(name)")
        }
        // 删之前先认"装出去的副本"（内容哈希一致才算我们的）：--purge 才一起删，不然只报。
        // 先认后删 —— 条目没了就再也对不了哈希。
        var copies: [SSHKey.InstalledCopy] = []
        if item.kind == .sshKey {
            let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
            let parsed = try? SSHKey.parsePrivate(value)
            let pub = (parsed?.publicKeyBlob.flatMap { SSHKey.publicKeyLine(blob: $0, comment: item.name) }) ?? ""
            copies = SSHKey.installedCopies(name: item.name, privatePEM: value, publicLine: pub)
        }
        let mine = copies.filter { $0.matches }
        for c in copies {
            note("\(c.matches ? "副本" : "内容不一样（不碰）")：\(c.kind) \(c.path)")
        }
        try vault.delete(item: item, actor: "cli:uid\(getuid())")
        out("删了 \(item.projectSlug)/\(item.kind.rawValue)/\(item.name)")
        if !mine.isEmpty {
            if args.bool("purge") {
                for c in mine { try? FileManager.default.removeItem(atPath: c.path) }
                out("副本也删了：\(mine.map { $0.path }.joined(separator: "、"))")
            } else {
                out("还有 \(mine.count) 份内容一致的副本在盘上；要一起删加 --purge")
            }
        }

    case "export":
        let sub = args.need(0, "export 子命令：ssh/public")
        if sub == "public" {
            // 公钥行到 stdout：创建完要拿公钥、管理页上"复制公钥"都走这条
            let name = positionalName(fallbackHint: "要导出公钥的 ssh_key 条目名")
            let vault = openVault()
            guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey,
                                            environment: args.flag("env")) else {
                fail("\(projectSlug) 里没有 ssh_key \(name)")
            }
            let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
            let parsed: ParsedSSHKey
            do { parsed = try SSHKey.parsePrivate(value) } catch { fail("私钥解析失败：\(error)") }
            guard let blob = parsed.publicKeyBlob,
                  let line = SSHKey.publicKeyLine(blob: blob, comment: args.flag("comment") ?? name) else {
                fail("这把 key 推不出公钥（老式 PEM 私钥没有明文公钥段）")
            }
            out(line)
            return
        }
        guard sub == "ssh" else { fail("export 只支持 ssh/public；token 直接 keyland get --out") }
        let name = positionalName(fallbackHint: "要导出的 ssh_key 条目名")
        let vault = openVault()
        guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 ssh_key \(name)")
        }
        if args.bool("icloud") {
            guard Settings.isOn(vault, Settings.cloudKey) else {
                fail("云开关是关的（keyland config cloud on 打开才往 iCloud 放东西）")
            }
            // 公钥进 iCloud Drive：公开材料，随便放。私钥**不放**任何同步盘 —— 明文进 iCloud Drive
            // 就是进每一台设备的磁盘和每一次备份。要到别的机器：keyland sync push（加密容器）。
            guard let cloud = BackupStore.cloudDir() else {
                fail("这台机器没有 iCloud Drive 容器（登录 iCloud 且开了 iCloud Drive 才有）")
            }
            let dir = cloud.appendingPathComponent("keyland/ssh", isDirectory: true)
            do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            catch { fail("建 \(dir.path) 失败：\(error.localizedDescription)") }
            let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
            let parsed: ParsedSSHKey
            do { parsed = try SSHKey.parsePrivate(value) } catch { fail("私钥解析失败：\(error)") }
            guard let blob = parsed.publicKeyBlob,
                  let line = SSHKey.publicKeyLine(blob: blob, comment: args.flag("comment") ?? item.name) else {
                fail("这把钥匙推不出公钥（老式 PEM？），进不了 iCloud")
            }
            let pubPath = dir.appendingPathComponent(item.name + ".pub").path
            let pfd = open(pubPath, O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL), mode_t(0o644))
            guard pfd >= 0 else {
                fail(errno == EEXIST ? "\(pubPath) 已存在，不给覆盖（要覆盖加 --force）"
                                     : "写 \(pubPath) 失败：\(String(cString: strerror(errno)))")
            }
            _ = fchmod(pfd, mode_t(0o644))
            let n = Data(line.utf8).withUnsafeBytes { buf in write(pfd, buf.baseAddress, buf.count) }
            close(pfd)
            guard n > 0 else { fail("写 \(pubPath) 不完整") }
            vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.export, project: item.projectSlug,
                              item: item.name, kind: item.kind.rawValue, ok: true, detail: "icloud pub=\(pubPath)")
            out("公钥 → \(pubPath)（0644）")
            out("  私钥不进同步盘（明文进 iCloud Drive = 进每一台设备的磁盘与每次备份）。要到别的机器：")
            out("    keyland sync push        # 加密容器进 iCloud 的 keyland/，另一台 pull")
            out("    或菜单栏那一行 ⌥-点「分享…」/ export ssh --dest 导出文件，交给 1Password 那类应用")
            out("  Apple 自家的 iCloud 钥匙串 SSH 通道第三方进不去（com.apple.ssh.passphrases 只给 Apple 的 ssh）；")
            out("  keyland 走自己的 access group 那条路要 provisioning profile 签名 —— 签名到位就做（roadmap）")
        } else {
        // --dest 可以是目录（写进 <目录>/<条目名>）或完整文件路径
        let rawDest = ((args.flag("dest") ?? "~/.ssh/\(item.name)") as NSString).expandingTildeInPath
        var destIsDir: ObjCBool = false
        let dest = (FileManager.default.fileExists(atPath: rawDest, isDirectory: &destIsDir) && destIsDir.boolValue)
            ? (rawDest as NSString).appendingPathComponent(item.name)
            : rawDest
        let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        // O_EXCL：默认拒绝覆盖已有私钥，覆盖要显式 --force；权限靠 open 的 mode + fchmod 兜住 umask 窗口
        let flags = O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL)
        let fd = open(dest, flags, mode_t(0o600))
        guard fd >= 0 else {
            let why = String(cString: strerror(errno))
            fail(errno == EEXIST ? "\(dest) 已存在，不给覆盖（要覆盖加 --force）" : "打开 \(dest) 失败：\(why)")
        }
        let written = value.withUnsafeBytes { buf in write(fd, buf.baseAddress, buf.count) }
        _ = fchmod(fd, mode_t(0o600))
        close(fd)
        guard written == value.count else { fail("写 \(dest) 不完整（\(written)/\(value.count) B）") }
        // 公钥跟着出去一份：<dest>.pub。是公开材料，但没有它这把钥匙就装不到任何地方。
        var pubNote = ""
        if let parsed = try? SSHKey.parsePrivate(value), let blob = parsed.publicKeyBlob,
           let line = SSHKey.publicKeyLine(blob: blob, comment: item.name) {
            let pubPath = dest + ".pub"
            let pfd = open(pubPath, O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL), mode_t(0o644))
            if pfd >= 0 {
                _ = fchmod(pfd, mode_t(0o644))   // 进程 umask 是 0077，不补这下公钥也是 0600（公钥该 0644）
                let n = Data(line.utf8).withUnsafeBytes { buf in write(pfd, buf.baseAddress, buf.count) }
                close(pfd)
                pubNote = n > 0 ? "，公钥 \(pubPath)" : "（\(pubPath) 没写完整）"
            } else {
                pubNote = errno == EEXIST
                    ? "（\(pubPath) 已存在，没动它）"
                    : "（\(pubPath) 写不了：\(String(cString: strerror(errno)))）"
            }
        } else {
            pubNote = "（老式 PEM 推不出公钥，没有 .pub —— 用 keyland verify ssh --pub 对一下指纹）"
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.export, project: item.projectSlug,
                          item: item.name, kind: item.kind.rawValue, ok: true, detail: "dest=\(dest) bytes=\(value.count)")
        var suffix = ""
        if args.bool("ssh-add") || args.bool("ssh-add-plain") {
            var sshAddArgs = [String]()
            if args.bool("ssh-add") { sshAddArgs.append("--apple-use-keychain") }
            sshAddArgs.append(dest)
            let r = runTool("/usr/bin/ssh-add", sshAddArgs)
            guard r.rc == 0 else { fail("ssh-add 失败（rc=\(r.rc)）：\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))") }
            suffix = "，已 ssh-add\(args.bool("ssh-add") ? " --apple-use-keychain" : "")"
        }
        out("导出 \(item.projectSlug)/\(item.name) → \(dest)（0600，\(value.count) B）\(pubNote)\(suffix)")
        }

    case "install":
        // 把公钥装到目标主机的 ~/.ssh/authorized_keys（ssh-copy-id 干的事，去重按整行比）。
        // 私钥不出本机：连接走这台机器的 ssh，签名走 keyland 自己的 agent。
        let sub = args.need(0, "install 子命令：ssh")
        guard sub == "ssh" else { fail("install 只支持 ssh") }
        let name = positionalName(fallbackHint: "要装的 ssh_key 条目名")
        guard let target = args.flag("target"), !target.isEmpty else {
            fail("得给 --target user@host（公钥装到那台机器的 ~/.ssh/authorized_keys）")
        }
        let vault = openVault()
        guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 ssh_key \(name)")
        }
        let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        let parsed: ParsedSSHKey
        do { parsed = try SSHKey.parsePrivate(value) } catch { fail("私钥解析失败：\(error)") }
        guard let blob = parsed.publicKeyBlob else {
            fail("老式 PEM 推不出公钥，装不了；先 ssh-keygen 把它转成 openssh 格式再存进来")
        }
        guard let line = SSHKey.publicKeyLine(blob: blob, comment: args.flag("comment") ?? item.name) else {
            fail("公钥行拼不出来（blob 坏了）")
        }
        let script = SSHInstall.remoteScript(pubLine: line)
        var sshArgs = [String]()
        if let port = args.flag("port") { sshArgs += ["-p", port] }
        sshArgs += [target, script]
        if args.bool("dry-run") {
            out("（dry-run，没连）要装的公钥：\(line)")
            out("ssh \(sshArgs.map { SSHInstall.shellQuote($0) }.joined(separator: " "))")
        } else {
            let r = runToolCapturingStdout("/usr/bin/ssh", sshArgs)
            guard r.rc == 0 else {
                fail("ssh 退出码 \(r.rc)（ssh 自己的话在上面；想先看看会跑什么就加 --dry-run）")
            }
            let said = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            let fingerprint = parsed.fingerprint ?? "无指纹"
            if said.contains("already") {
                out("\(target) 上已经装过这一条了，没重复写（\(fingerprint)）")
            } else if said.contains("added") {
                out("装好了：\(target) 的 authorized_keys 多了这一条（\(fingerprint)）")
            } else {
                out("ssh 跑完了（rc=0），但它没说 added/already —— 自己上去看一眼 ~/.ssh/authorized_keys")
            }
            vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.export,
                              project: item.projectSlug, item: item.name, kind: item.kind.rawValue,
                              ok: true, detail: "install ssh → \(target) \(fingerprint)")
        }

    case "verify":
        let sub = args.need(0, "verify 子命令：ssh")
        guard sub == "ssh" else { fail("verify 只支持 ssh") }
        let name = positionalName(fallbackHint: "要校验的 ssh_key 条目名")
        let pubRaw = requiredFlag("pub", "OpenSSH 自己算出来的公钥文件，例 ssh-keygen -y -f 私钥 > x.pub")
        let pubPath = (pubRaw as NSString).expandingTildeInPath
        guard let pubData = FileManager.default.contents(atPath: pubPath) else {
            fail("读不到 \(pubPath)")
        }
        guard let pubBlob = SSHKey.blob(fromPublicKeyLine: String(decoding: pubData, as: UTF8.self)) else {
            fail("\(pubPath) 不像一行 OpenSSH 公钥")
        }
        let vault = openVault()
        guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 ssh_key \(name)")
        }
        let stored = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        let derived = try SSHKey.parsePrivate(stored).fingerprint
        let sshFp = SSHKey.fingerprintSHA256(blob: pubBlob)
        out("库里记的指纹   \(item.publicHint ?? "（没记）")")
        out("库里字节推的    \(derived ?? "（推不出：老式 PEM？）")")
        out("OpenSSH 算的    \(sshFp)")
        guard let storedFP = item.publicHint, let derivedFP = derived, storedFP == sshFp, derivedFP == sshFp else {
            vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.verify, project: item.projectSlug, item: item.name,
                              kind: item.kind.rawValue, ok: false, detail: "指纹不一致")
            fail("指纹不一致")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.verify, project: item.projectSlug, item: item.name,
                          kind: item.kind.rawValue, ok: true, detail: "指纹一致 \(sshFp)")
        out("一致 ✓")

    case "ssh-sock":
        let sock = paths.sshSocketURL.path
        guard AgentService.probeUNIX(sock) else {
            if FileManager.default.fileExists(atPath: sock) {
                fail("\(sock) 在，但没人听（agent 被 kill -9 过）；重跑 keyland serve")
            }
            fail("没有 \(sock)；先跑 keyland serve（或 keyland agent install）")
        }
        if args.bool("print-env") { out("export SSH_AUTH_SOCK=\"" + sock + "\"") } else { out(sock) }

    case "unlock", "lock":
        // 这两个命令自己不碰 KEK，口令只是转交给正在跑的 agent —— 库里那份解密由 agent 做
        // 这里 args 已经不含命令名，所以条目名是 positional[0]
        let name = args.flag("name") ?? args.need(0, "要解锁/收回的 ssh_key 条目名")
        var obj: [String: JSONValue] = ["name": .string(name)]
        if let p = args.flag("project") { obj["project"] = .string(p) }
        if let e = args.flag("env") { obj["environment"] = .string(e) }
        let path: String
        if command == "unlock" {
            obj["passphrase"] = .string(readSecretFromArgs(args, noun: "passphrase"))
            if let ttl = args.flag("ttl") {
                guard let n = Int(ttl), n > 0 else { fail("--ttl 得是正整数秒") }
                obj["ttl"] = .int(n)
            }
            path = "/v1/ssh/unlock"
        } else {
            path = "/v1/ssh/lock"
        }
        let body = Data(JSONValue.object(obj).serialized())
        let reply: UDSClient.Reply
        do {
            // bcrypt_pbkdf 是按轮数算钱的，别拿 5 s 的默认超时去卡它
            reply = try UDSClient.request(socketPath: paths.agentSocketURL.path, method: "POST",
                                          path: path, body: body, timeoutMs: 120_000)
        } catch let e as KeylandError {
            fail(e.message)
        } catch {
            fail("\(error)")
        }
        guard reply.status == 200 else { fail("agent 说（\(reply.status)）：\(reply.message)") }
        if command == "unlock" {
            let v = (try? JSON.parse(reply.body)) ?? .null
            if let exp = v["expiresAt"]?.intValue {
                out("可以签了 ✓ 到期 \(iso(exp))（到期后 agent 自己收回）")
            } else {
                out("可以签了 ✓ 到 agent 退出为止")
            }
        } else {
            let v = (try? JSON.parse(reply.body)) ?? .null
            if v["locked"]?.boolValue == true {
                out("已收回 ✓ agent 不再拿它签名")
            } else {
                out("没什么可收回：这把本来就不在 unlock 状态（没口令的 key 一直可签）")
            }
        }

    case "gen":
        // token 的形状表在 KeylandCore/Tokens.swift：本地能造的那些（自家 key、webhook secret、
        // 随机口令）与"只有对方签发才有用"的那些（GitHub / AWS / Stripe / JWT）分开，
        // 后者给值时只校验形状，绝不假装生成一条废品存进库。
        if args.positional.isEmpty || args.positional.first == "ls" {
            var rows = [["FORMAT", "谁能造", "干什么用"]]
            for f in Tokens.all { rows.append([f.id, f.issuer.label, f.usage]) }
            out(columnar(rows))
            out("本地能造的那些：keyland add NAME --format <FORMAT>（不给值就现造一条，值不落 argv 也不打屏）")
            out("「××才能签发」的那些：只能把对方给的那条存进来，--format 会顺手校验形状：")
            out("  printf 'ghp_…' | keyland add GITHUB_TOKEN --stdin --format github-pat")
        } else {
            let id = args.positional.first!
            guard Tokens.find(id) != nil else { fail("token 种类不认识：\(id)（keyland gen ls）") }
            let count = Int(args.flag("count") ?? "1") ?? 0
            guard count >= 1, count <= 20 else { fail("--count 要 1-20") }
            do {
                for _ in 1...count { out(try Tokens.generate(as: id)) }
            } catch let e as RotationError { fail(e.description) }
            note("打出来的值会留在终端回滚里；直接入库用 keyland add NAME --format \(id)（不打出来）")
        }

    case "rotate":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let item = needItem(vault, args, name: name)
        let current = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        guard String(bytes: current, encoding: .utf8) != nil else {
            fail("这一条的值不是 UTF-8 文本，认不出是哪种 token；给 --format 指明要换成哪一类")
        }
        let format: TokenFormat
        if let raw = args.flag("format") {
            guard let found = Tokens.find(raw) else { fail("--format 不认识：\(raw)（keyland gen ls）") }
            format = found
        } else if let guess = Tokens.infer(String(decoding: current, as: UTF8.self)) {
            format = guess
        } else {
            fail("认不出这一条现在是哪种 token（开头「\(String(decoding: current.prefix(8), as: UTF8.self))」）；"
                 + "用 --format 指定，看 keyland gen ls")
        }
        let next: String
        do { next = try Tokens.generate(as: format.id) }
        catch let e as RotationError {
            // 本地造不出来的东西，"换新"的正路是去对方那儿签一条 —— 有插件就问插件怎么去，
            // 没有就给默认步骤（说去哪儿 + 要人贴）。明文不递出去（value: nil）。
            let runner = PluginRunner(plugins: Plugins.discover(paths: paths))
            do {
                let steps = try runner.installSteps(item: item, format: format, reason: "rotate", value: nil)
                out("换新的步骤：")
                for s in steps { out("  " + s.line(fallbackName: name)) }
                if steps.contains(where: { $0.kind == .input }) {
                    out("贴回来：printf '…' | keyland set \(name) --stdin --format \(format.id)")
                }
            } catch let err as KeylandError {
                note("插件步骤问不出来：\(err.message)")
            }
            fail(e.description)
        }
        let updated = try vault.update(item: item, to: Data(next.utf8), reason: "轮换（\(format.id)）",
                                       actor: "cli:uid\(getuid())", hint: format.hint(next))
        out("\(item.name) v\(item.version) → v\(updated.version)：新值按 \(format.id) 的形状盖上去了")
        out("  旧值还在 item_history 的第 \(item.version) 版里（也是密文）：keyland history \(name)")
        out("  用它的那边（自家服务的配置、webhook 设置…）也得换成新值 —— 旧值在那边并没失效")

    case "history":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let item = needItem(vault, args, name: name)
        let versions = try vault.history(itemId: item.id)
        if versions.isEmpty {
            out("\(item.name) 没被换过：还是 v\(item.version)（\(iso(item.createdAt)) 存进来的）")
        } else {
            var rows = [["VERSION", "什么时候", "为什么"]]
            for (v, ts, reason) in versions { rows.append(["v\(v)", iso(ts), reason ?? "-"]) }
            out(columnar(rows))
            out("现在生效的是 v\(item.version)；每条最多留 \(Vault.defaultRetainedVersions) 版旧值"
                + "（库里 meta 的 retain_versions 可调，旧版都是密文）")
        }

    case "expires":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let item = needItem(vault, args, name: name)
        var ts: Int?
        if !args.bool("clear") {
            guard let raw = args.flag("expires") else {
                fail("得给 --expires YYYY-MM-DD，或者 --clear 让它不再过期")
            }
            guard let parsed = Util.parseLocalDate(raw) else { fail("--expires 要 YYYY-MM-DD，例 2027-01-31") }
            ts = parsed
        }
        _ = try vault.setExpiry(item: item, to: ts, actor: "cli:uid\(getuid())")
        out("\(item.name) 的到期时间：\(ts.map { iso($0) } ?? "不再过期")")
        if ts != nil {
            out("  到期提醒按新时间重来：还剩 7 天 / 1 天 / 已过期 各一次，旧那份去重记录挡不住它")
        }

    case "mcp":
        // 客户端配置里的 command 必须是绝对路径，env 也得带上：客户端起的子进程不继承你现在这个 shell
        if args.bool("print-config") {
            let binary = (try? LaunchAgent.absoluteExecutable(CommandLine.arguments[0]))
                ?? CommandLine.arguments[0]
            var server: [String: JSONValue] = [
                "command": .string(binary),
                "args": .array(["mcp"].map { JSONValue.string($0) }
                    + (args.bool("allow-reveal") ? [.string("--allow-reveal")] : [])),
            ]
            if let home = ProcessInfo.processInfo.environment["KEYLAND_HOME"], !home.isEmpty {
                server["env"] = .object(["KEYLAND_HOME": .string(home)])
            }
            let config = JSONValue.object(["mcpServers": .object(["keyland": .object(server)])])
            out(String(decoding: config.serialized(pretty: true), as: UTF8.self))
            note("贴进客户端的 MCP 配置（Claude Desktop / Cursor / Claude Code 都是这一段，位置不同）")
            break
        }
        // stdio 上的 MCP 服务：stdout 是协议通道，一条都不许打别的东西上去（日志走 stderr）
        let vault = openVault()
        let server = MCPServer(vault: vault, allowReveal: args.bool("allow-reveal"))
        server.run()

    case "audit":
        let vault = openVault()
        let limit = Int(args.flag("limit") ?? "30") ?? 30
        var rows = [["WHEN", "ACTOR", "ACTION", "PROJECT", "ITEM", "KIND", "OK", "DETAIL"]]
        for r in try vault.recentAudit(limit: limit) {
            rows.append([iso(r.ts), r.actor, r.action, r.project ?? "-", r.item ?? "-", r.kind ?? "-",
                         r.ok ? "y" : "n", r.detail ?? "-"])
        }
        out(columnar(rows))

    case "backup":
        let vault = openVault()
        let store = BackupStore(paths: paths, installTag: vault.installId ?? "")
        // 口令一律不进 argv:ps 里躺着的口令等于写在备份文件旁边
        let useKEK = args.bool("from-kek")
        let key: Data
        let salt: Data?
        let rounds: UInt32
        var shown: String? // 只有 --gen-passphrase 才会把口令打出来一次
        var phrase: String? // 口令派生时留一份,交给钥匙串托管用(不进 argv、不进审计)
        if useKEK {
            key = Backup.deriveKey(kek: try vault.kek())
            salt = nil
            rounds = 0
        } else {
            let p: String
            if args.bool("gen-passphrase") {
                p = Backup.generatePassphrase()
                shown = p
            } else {
                p = readSecretFromArgs(args, noun: "passphrase")
                if let why = Backup.passphraseProblem(p) { fail(why) }
            }
            phrase = p
            // 派生用的 salt 必须就是写进头部那一串,所以在这里生成再交给 seal
            let s = Util.randomBytes(Backup.saltSize)
            rounds = Backup.defaultRounds
            key = Backup.deriveKey(passphrase: p, salt: s, rounds: rounds)
            salt = s
        }
        let manifest = try Backup.snapshot(of: vault)
        if manifest.items.isEmpty { note("库里一条都没有,这份备份是空的") }
        let bytes = try Backup.seal(manifest, key: key, kdf: useKEK ? .kekHKDF : .pbkdf2SHA512,
                                    rounds: rounds, salt: salt)
        let written: URL
        if let outRaw = args.flag("out") {
            // 显式 --out 就是"我要这个文件名",不参与 backups/ 的排序与保留
            let dest = (outRaw as NSString).expandingTildeInPath
            let fd = open(dest, O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL), mode_t(0o600))
            guard fd >= 0 else {
                let why = String(cString: strerror(errno))
                fail(errno == EEXIST
                    ? "\(dest) 已存在,不给覆盖(确实要覆盖加 --force;想按时间存就别给 --out)"
                    : "打开 \(dest) 失败:\(why)")
            }
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
            _ = fchmod(fd, mode_t(0o600))
            close(fd)
            guard n == bytes.count else { fail("写 \(dest) 不完整(\(n)/\(bytes.count) B)") }
            written = URL(fileURLWithPath: dest)
        } else {
            written = try store.write(bytes, prefix: "keyland")
        }
        var lines = ["备份 \(manifest.items.count) 条 → \(written.path)(\(bytes.count) B,0600)"]
        lines.append(useKEK
            ? "密钥:本机 KEK 派生(HKDF)—— 换台机器解不开,别把它当异地备份"
            : "密钥:口令派生 PBKDF2-HMAC-SHA512,\(rounds) 轮")
        if let p = shown {
            lines.append("口令(只打这一次,抄进密码管理器):\(p)")
        }
        // 口令交给系统托管:同机恢复不再问人。--no-keychain 关掉;交给 iCloud 要显式 --icloud-sync。
        if let p = phrase, !args.bool("no-keychain") {
            let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
            if let w = rec.warning { note("警告：\(w)") }
            let name = args.flag("recovery") ?? Recovery.defaultName(backupFile: written.lastPathComponent)
            let sync = args.bool("icloud-sync")
            do {
                try rec.save(RecoveryEntry(name: name, passphrase: p,
                                           backupFile: written.lastPathComponent,
                                           installTag: vault.installId.map { String($0.prefix(8)) },
                                           synchronizable: sync, savedAt: Util.now()))
                lines.append(sync
                    ? "口令也托管了:\(name) → \(rec.description),并交给 iCloud 钥匙串同步(端到端加密,新机器上能不能拿到取决于你的 Apple ID)"
                    : "口令也托管了:\(name) → \(rec.description)(不进 iCloud ⇒ 换机器还是得靠口令本身)")
            } catch let e as KeylandError {
                note("口令没能托管:\(e.message)\n  备份文件本身没问题;自己把口令抄到安全的地方,否则这份备份只有握着口令的人才解得开")
            }
        } else if !useKEK {
            lines.append("口令没记在 keyland 里。忘了就谁也解不开这份备份,包括 keyland 自己。")
        }
        if args.flag("out") == nil {
            let keep = Int(args.flag("keep") ?? "\(BackupRetention.local)") ?? BackupRetention.local
            let cloudKeep = Int(args.flag("cloud-keep") ?? "\(BackupRetention.cloud)") ?? BackupRetention.cloud
            if args.bool("cloud") && !Settings.isOn(vault, Settings.cloudKey) {
                note("云开关是关的（keyland config cloud on 才往 iCloud 放），这份只留了本地")
            } else if args.bool("cloud") {
                if let cloud = try store.copyToCloud(written, keep: cloudKeep) {
                    lines.append("也放进 iCloud Drive 了:\(cloud.path)(云端留 \(cloudKeep) 份)")
                } else {
                    note("这台机器没有 iCloud Drive 容器,只留了本地那份")
                }
            }
            let gone = try store.prune(keepLocal: keep, keepCloud: cloudKeep)
            lines.append("本地留 \(keep) 份,这次清掉 \(gone.count) 份最旧的")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.backup, project: nil, item: nil, kind: nil,
                          ok: true,
                          detail: "\(manifest.items.count) 条 kdf=\(useKEK ? "kek" : "pbkdf2:\(rounds)") file=\(written.lastPathComponent)")
        out(lines.joined(separator: "\n"))

    case "restore":
        let raw = args.need(0, "备份文件路径(.klb)")
        let src = (raw as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: src) else { fail("没有这个文件:\(src)") }
        let vault = openVault()
        // iCloud 上可能只是个占位,先确保真落到盘上再读
        do { try BackupStore.ensureDownloaded(URL(fileURLWithPath: src)) } catch let e as KeylandError { fail(e.message) }
        guard let bytes = FileManager.default.contents(atPath: src) else { fail("读不到 \(src)") }
        let params: (kdf: BackupKDF, rounds: UInt32, salt: Data)
        do { params = try Backup.parameters(of: bytes) } catch let e as KeylandError { fail(e.message) }
        let key: Data
        var keySource = "kek"
        if params.kdf == .kekHKDF {
            key = Backup.deriveKey(kek: try vault.kek())
        } else {
            // 口令来源:显式给的 > 本机托管的 > 问用户。用了托管的要说出来,不能悄悄用。
            let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
            let stem = URL(fileURLWithPath: src).lastPathComponent
            let picked: (value: String, source: Recovery.Source)?
            do {
                picked = try Recovery.passphrase(explicit: peekSecretFromArgs(args, noun: "passphrase"),
                                                 from: rec, backupFile: stem, name: args.flag("recovery"))
            } catch let e as KeylandError { fail(e.message) }
            let phrase: String
            if let p = picked {
                phrase = p.value
                switch p.source {
                case .provided: keySource = "provided"
                case .stored(let name):
                    keySource = "stored:\(name)"
                    note("用了本机托管的口令:\(name)(\(rec.description))。要改用手里的口令:--stdin / --passphrase-from-file P")
                }
            } else {
                phrase = readSecretFromArgs(args, noun: "passphrase")
                keySource = "provided"
            }
            key = Backup.deriveKey(passphrase: phrase, salt: params.salt, rounds: params.rounds)
        }
        let manifest: BackupManifest
        do { manifest = try Backup.open(bytes, key: key) } catch let e as KeylandError { fail(e.message) }
        if manifest.installId != (vault.installId ?? "") {
            note("这份备份来自另一次装机(install \(manifest.installId.prefix(8))),恢复就是把那边的条目搬进这个库")
        }
        let mode: Backup.RestoreMode = args.bool("replace") ? .replace : .merge
        if mode == .replace, !args.bool("yes") {
            fail("--replace 会先把库里所有条目删掉再写。想清楚加 --yes;先想看看结果就跑 --dry-run")
        }
        let report: Backup.RestoreReport
        do { report = try Backup.restore(manifest, into: vault, mode: mode, dryRun: args.bool("dry-run")) }
        catch let e as KeylandError { fail(e.message) }
        let label = report.dryRun ? "试演(库没动):" : (mode == .replace ? "重建:" : "合并:")
        var lines = ["\(label)备份 \(manifest.items.count) 条 → 写入 \(report.written),"
            + "跳过 \(report.skipped),冲突 \(report.conflicts.count)"]
        if !report.conflicts.isEmpty {
            lines.append("冲突的这几条库里原有值保持不动(merge 不覆盖):")
            lines.append(contentsOf: report.conflicts.map { "  \($0)" })
        }
        if !report.dryRun {
            lines.append("动手前给库留了一份:在 \(paths.backupsDir.path) 里找 pre-restore-*.klb")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.restore, project: nil, item: nil, kind: nil,
                          ok: true,
                          detail: "\(report.dryRun ? "dry-run " : "")\(manifest.items.count) 条"
                              + " mode=\(mode == .replace ? "replace" : "merge")"
                              + " kdf=\(params.kdf == .kekHKDF ? "kek" : "pbkdf2") key=\(keySource)"
                              + " 写入\(report.written) 跳过\(report.skipped) 冲突\(report.conflicts.count)"
                              + " file=\(URL(fileURLWithPath: src).lastPathComponent)")
        out(lines.joined(separator: "\n"))

    case "sync":
        // 多设备同步：以备份为单位（Sync.swift 顶上写了为什么不搬 SQLite）。
        // push 手动跑 —— 备份要口令/KEK，没人看着的定时器里拿不到（和 backup 同一条规矩）。
        let sub = args.positional.first ?? "status"
        let vault = openVault()
        let store = BackupStore(paths: paths, installTag: vault.installId ?? "")
        switch sub {
        case "status":
            let s = try Sync.status(vault: vault, store: store)
            var lines: [String] = []
            lines.append(s.cloudAvailable
                ? "云端 keyland/：\(s.cloudFiles.count) 份（新的在前）"
                : "这台机器没有 iCloud Drive 容器 —— 云同步用不了，本地备份照常（keyland backup）")
            for u in s.cloudFiles.prefix(3) { lines.append("  \(u.lastPathComponent)") }
            if s.cloudFiles.count > 3 { lines.append("  …… \(s.cloudFiles.count - 3) 份更旧的") }
            lines.append("本地 backups/：\(s.localFiles.count) 份")
            for u in s.localFiles.prefix(3) { lines.append("  \(u.lastPathComponent)") }
            if s.localFiles.count > 3 { lines.append("  …… \(s.localFiles.count - 3) 份更旧的") }
            lines.append("上次 push：\(s.lastPushAt.map { iso($0) } ?? "没推过")")
            lines.append("上次 pull：\(s.lastPullAt.map { iso($0) } ?? "没拉过")")
            out(lines.joined(separator: "\n"))

        case "push":
            // 取钥匙的路子和 `backup` 一模一样：--from-kek（换机器解不开）或口令派生。
            let useKEK = args.bool("from-kek")
            let key: Data
            let salt: Data?
            let rounds: UInt32
            var shown: String?
            var phrase: String?
            if useKEK {
                key = Backup.deriveKey(kek: try vault.kek())
                salt = nil
                rounds = 0
            } else {
                let p: String
                if args.bool("gen-passphrase") {
                    p = Backup.generatePassphrase()
                    shown = p
                } else {
                    p = readSecretFromArgs(args, noun: "passphrase")
                    if let why = Backup.passphraseProblem(p) { fail(why) }
                }
                phrase = p
                let s = Util.randomBytes(Backup.saltSize)
                rounds = Backup.defaultRounds
                key = Backup.deriveKey(passphrase: p, salt: s, rounds: rounds)
                salt = s
            }
            let keep = Int(args.flag("keep") ?? "\(BackupRetention.local)") ?? BackupRetention.local
            let cloudKeep = Int(args.flag("cloud-keep") ?? "\(BackupRetention.cloud)") ?? BackupRetention.cloud
            let pushed: (local: URL, cloud: URL?, items: Int)
            do {
                pushed = try Sync.push(vault: vault, store: store, key: key,
                                       kdf: useKEK ? .kekHKDF : .pbkdf2SHA512,
                                       rounds: rounds, salt: salt,
                                       keepLocal: keep, keepCloud: cloudKeep,
                                       toCloud: Settings.isOn(vault, Settings.cloudKey))
            } catch let e as KeylandError { fail(e.message) }
            out("push：\(pushed.items) 条 → \(pushed.local.path)（本地留 \(keep) 份）")
            if let cloud = pushed.cloud {
                out("  云端：\(cloud.path)（云端留 \(cloudKeep) 份）")
            } else {
                note(Settings.isOn(vault, Settings.cloudKey)
                    ? "这台机器没有 iCloud Drive 容器，只推了本地那份 —— 另一台机器要用 --file 拿"
                    : "云开关是关的（keyland config cloud on 打开），只推了本地那份")
            }
            if let p = shown { out("口令（只打这一次；另一台机器 pull 就靠它）：\(p)") }
            // 口令托管和 backup 同一套规矩：--no-keychain 关掉，跨机器要 --icloud-sync 交给 iCloud 钥匙串
            if let p = phrase, !args.bool("no-keychain") {
                let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
                if let w = rec.warning { note("警告：\(w)") }
                let name = args.flag("recovery") ?? Recovery.defaultName(backupFile: pushed.local.lastPathComponent)
                let sync = args.bool("icloud-sync")
                do {
                    try rec.save(RecoveryEntry(name: name, passphrase: p,
                                               backupFile: pushed.local.lastPathComponent,
                                               installTag: vault.installId.map { String($0.prefix(8)) },
                                               synchronizable: sync, savedAt: Util.now()))
                    out("口令也托管了：\(name) → \(rec.description)"
                        + (sync ? "，并交给 iCloud 钥匙串同步（端到端加密）" : "（不进 iCloud ⇒ 换机器还是得靠口令本身）"))
                } catch let e as KeylandError {
                    note("口令没能托管：\(e.message)\n  推是推上去了；另一台机器 pull 要的口令自己抄到安全的地方")
                }
            } else if !useKEK {
                out("口令没记在 keyland 里。忘了就谁也解不开这份备份，包括 keyland 自己。")
            }
            vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.backup,
                              project: nil, item: nil, kind: nil, ok: true,
                              detail: "sync push \(pushed.items) 条 → \(pushed.local.lastPathComponent)"
                                      + (pushed.cloud != nil ? " + 云端" : "（无云端）"))

        case "pull":
            let dry = args.bool("dry-run")
            let source: URL
            do {
                if let raw = args.flag("file") {
                    let u = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
                    guard FileManager.default.fileExists(atPath: u.path) else { fail("没有这个文件：\(u.path)") }
                    source = u
                } else {
                    guard let newest = try store.cloudList().first else {
                        fail("iCloud 的 keyland/ 里没有备份 —— 先在另一台机器上 keyland sync push（或者 --file 指一份）")
                    }
                    source = newest
                }
            } catch let e as KeylandError { fail(e.message) }
            do { try BackupStore.ensureDownloaded(source) } catch let e as KeylandError { fail(e.message) }
            guard let bytes = FileManager.default.contents(atPath: source.path) else { fail("读不到 \(source.path)") }
            let params: (kdf: BackupKDF, rounds: UInt32, salt: Data)
            do { params = try Backup.parameters(of: bytes) } catch let e as KeylandError { fail(e.message) }
            // 取钥匙的路子和 `restore` 一样：显式给的 > 本机托管的 > 问人
            let key: Data
            if params.kdf == .kekHKDF {
                key = Backup.deriveKey(kek: try vault.kek())
            } else {
                let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
                let picked: (value: String, source: Recovery.Source)?
                do {
                    picked = try Recovery.passphrase(explicit: peekSecretFromArgs(args, noun: "passphrase"),
                                                     from: rec, backupFile: source.lastPathComponent,
                                                     name: args.flag("recovery"))
                } catch let e as KeylandError { fail(e.message) }
                let phrase: String
                if let p = picked {
                    phrase = p.value
                    if case .stored(let name) = p.source {
                        note("用了本机托管的口令：\(name)（\(rec.description)）。要改用手里的：--stdin / --passphrase-from-file")
                    }
                } else {
                    phrase = readSecretFromArgs(args, noun: "passphrase")
                }
                key = Backup.deriveKey(passphrase: phrase, salt: params.salt, rounds: params.rounds)
            }
            let pulled: (source: URL, report: Backup.RestoreReport, items: Int)
            do {
                pulled = try Sync.pull(vault: vault, store: store, key: key, file: source, dryRun: dry)
            } catch let e as KeylandError { fail(e.message) }
            out("pull：\(pulled.source.lastPathComponent)（\(pulled.items) 条）\(dry ? " —— dry-run，库里没动" : "")")
            out("  写入 \(pulled.report.written) 条，同名同值跳过 \(pulled.report.skipped) 条，冲突 \(pulled.report.conflicts.count) 条")
            for c in pulled.report.conflicts {
                out("  冲突：\(c) —— 本地赢，没覆盖。要以对方为准：keyland restore \(pulled.source.path) --replace")
            }
            if !dry {
                vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.restore,
                                  project: nil, item: nil, kind: nil, ok: true,
                                  detail: "sync pull \(pulled.source.lastPathComponent) 写入 \(pulled.report.written) 冲突 \(pulled.report.conflicts.count)")
            }

        default:
            fail("sync 子命令不认识：\(sub)（status / push / pull）")
        }

    case "recovery":
        let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
        if let w = rec.warning { note("警告：\(w)") }
        let sub = args.positional.isEmpty ? "ls" : args.positional[0]
        guard ["ls", "show", "rm"].contains(sub) else {
            fail("recovery 不认识子命令「\(sub)」:ls(列表)/ show NAME(打印口令)/ rm NAME(删掉)")
        }
        if sub == "rm" {
            let name = args.need(1, "要删掉的条目名(keyland recovery 先看列表)")
            let gone = ((try? rec.delete(name: name)) ?? false)
            guard gone else { fail("\(rec.description) 里没有名叫「\(name)」的条目") }
            recordRecoveryAudit("rm \(name)")
            out("删了 \(rec.description) 里的 \(name)。备份文件还在你手里,口令删掉不影响它 —— 只是以后得你自己报口令了")
        } else if sub == "show" {
            let name = args.need(1, "条目名")
            let found = (try? rec.read(name: name)) ?? nil
            guard let entry = found else { fail("\(rec.description) 里没有名叫「\(name)」的条目") }
            recordRecoveryAudit("show \(name) file=\(entry.backupFile ?? "-")")
            out(entry.passphrase)
        } else {
            let all = (try? rec.list()) ?? []
            if all.isEmpty {
                out("本机没托管任何恢复口令(\(rec.description))。keyland backup 之后自动进来;--no-keychain 会跳过这一步。")
            } else {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd HH:mm"
                var rows = [["NAME", "BACKUP FILE", "INSTALL", "SAVED", "SYNC"]]
                for e in all {
                    rows.append([e.name, e.backupFile ?? "-", e.installTag ?? "-",
                                 f.string(from: Date(timeIntervalSince1970: TimeInterval(e.savedAt))),
                                 e.synchronizable ? "iCloud" : "本机"])
                }
                out(columnar(rows))
            }
        }

    case "jobs":
        // 定期 job（§2）。`serve` / `ui run` 里那个 tick 跑的就是这一套；这里给的是能手跑、
        // 能在 CI 里钉住的那一面。不抢 flock：同一数据目录里多个进程同时醒着是允许的，
        // 谁把那一行从 pending 改成 running 谁跑（Jobs.swift）。
        let vault = openVault()
        let sink = CollectedNotifier()
        let runner = JobRunner(vault: vault,
                               backups: BackupStore(paths: paths, installTag: vault.installId ?? ""),
                               notifier: sink,
                               log: { _ in },   // tick 把行返回给我们了，别再从 note() 重复打一遍
                               plugins: Plugins.discover(paths: paths))
        let sub = args.positional.first ?? "ls"
        let now = args.flag("now").flatMap { Int($0) } ?? Util.now()
        switch sub {
        case "ls":
            try runner.prepare(now: now)
            var rows = [["KIND", "STATUS", "RUN AT", "ATTEMPTS", "LAST ERROR"]]
            for j in try vault.allJobs() {
                rows.append([j.kindRaw, j.status.rawValue, iso(j.runAt), String(j.attempts), j.lastError ?? "-"])
            }
            out(columnar(rows))
        case "run":
            try runner.prepare(now: now)
            let lines = try runner.tick(now: now)
            if lines.isEmpty {
                let next = try vault.allJobs().map(\.runAt).min()
                out("没有到点的 job" + (next.map { "，下一次排在 \(iso($0))" } ?? ""))
            } else {
                out(lines.joined(separator: "\n"))
            }
            // 通知中心在没有 bundle id 的地方用不了，所以命令行这一侧就是把该发的打出来
            for n in sink.collected { out("通知「\(n.title)」 \(n.body)") }
        default:
            fail("jobs 子命令不认识：\(sub)（ls / run）")
        }

    case "set":
        // 把新值盖到已有条目上。`add` 拒绝重名是故意的（别把新条目写到旧名字上），
        // 这条是插件流程的下半场：`plugin steps` 说"去对方那儿签一条、贴回来"，贴回来走它。
        let name = args.need(0, "条目名")
        let vault = openVault()
        let item = needItem(vault, args, name: name)
        guard hasValueSource(args) else {
            fail("得给值：--value-from-env NAME / --value-from-file PATH / --stdin")
        }
        let value = readValue(args)
        let format: TokenFormat?
        if let raw = args.flag("format") {
            guard let found = Tokens.find(raw) else { fail("--format 不认识：\(raw)（keyland gen ls）") }
            format = found
        } else {
            format = nil
        }
        if let format, let text = String(bytes: value, encoding: .utf8) {
            if let problem = format.check(text) {
                if args.bool("force") {
                    note("形状对不上，你说 --force 就照存：\(problem)")
                } else {
                    fail("\(format.label) 形状对不上：\(problem)\n  确认这条就是要存的那条，就加 --force")
                }
            }
        }
        // 提示字段跟着换：--hint 说了算；没说但认得出种类就按它的规矩来（头尾几位）；都不行就不动
        var hint = args.flag("hint")
        if hint == nil, let format, let text = String(bytes: value, encoding: .utf8) { hint = format.hint(text) }
        let reason = "换成贴进来的值" + (format.map { "（\($0.id)）" } ?? "")
        let updated = try vault.update(item: item, to: value, reason: reason,
                                       actor: "cli:uid\(getuid())", hint: hint)
        out("\(item.projectSlug)/\(item.environment)/\(item.name) v\(item.version) → v\(updated.version)（\(value.count) B）")
        out("  旧值还在 item_history 的第 \(item.version) 版里（也是密文）：keyland history \(name)")

    case "plugin":
        // 外部脚本挂进来（docs/plugins.md）。`ls`/`check` 不开库（没建库也能看装了什么），
        // `steps`/`health`/`call` 要碰条目与明文才开。
        let sub = args.positional.first ?? "ls"
        let plugins = Plugins.discover(paths: paths)
        switch sub {
        case "ls":
            if plugins.isEmpty {
                out("没装插件。插件 = <数据目录>/plugins/NAME/plugin.json + 钩子脚本；写法见 docs/plugins.md")
                break
            }
            var rows = [["NAME", "钩子", "管什么种类", "状态"]]
            for p in plugins {
                rows.append([p.manifest.name,
                             p.manifest.hooks.keys.sorted().joined(separator: "/"),
                             p.manifest.formats.isEmpty ? "全部" : p.manifest.formats.joined(separator: ","),
                             p.usable ? "可用" : "不可用"])
                for problem in p.problems { note("\(p.manifest.name)：\(problem)") }
            }
            out(columnar(rows))

        case "check":
            let target = Array(args.positional.dropFirst()).first
            let list = target.map { t in plugins.filter { $0.manifest.name == t } } ?? plugins
            if let target, list.isEmpty { fail("没有叫 \(target) 的插件（keyland plugin ls）") }
            if list.isEmpty { out("没装插件"); break }
            var bad = 0
            for p in list {
                if p.usable {
                    out("\(p.manifest.name)：OK（\(p.dir.path)）")
                    for (hook, rel) in p.manifest.hooks.sorted(by: { $0.key < $1.key }) {
                        out("  \(hook) → \(rel)")
                    }
                } else {
                    bad += 1
                    out("\(p.manifest.name)：不可跑（\(p.dir.path)）")
                    for problem in p.problems { out("  - \(problem)") }
                }
            }
            if bad > 0 { fail("\(bad) 个插件有问题（上面逐条列了）") }

        case "steps":
            let vault = openVault()
            let runner = PluginRunner(plugins: plugins)
            let itemName = Array(args.positional.dropFirst()).first
            let item: Item?
            let format: TokenFormat?
            if let itemName {
                let found = needItem(vault, args, name: itemName)
                item = found
                if let raw = args.flag("format") {
                    guard let f = Tokens.find(raw) else { fail("--format 不认识：\(raw)（keyland gen ls）") }
                    format = f
                } else {
                    // 认种类得看见值（rotate 也这么干，审计里留着）。看见 ≠ 递出去 ——
                    // 给不给插件由 --with-value 说了算。
                    let current = try vault.reveal(item: found, actor: "cli:uid\(getuid())")
                    guard let guess = Tokens.infer(String(decoding: current, as: UTF8.self)) else {
                        fail("认不出这一条是哪种 token；用 --format 指定（keyland gen ls）")
                    }
                    format = guess
                }
            } else {
                item = nil
                guard let raw = args.flag("format"), let f = Tokens.find(raw) else {
                    fail("没给条目名就得给 --format：keyland plugin steps --format github-pat")
                }
                format = f
            }
            var value: String?
            if args.bool("with-value") {
                guard let item else { fail("--with-value 要给条目名（值在条目上）") }
                value = String(decoding: try vault.reveal(item: item, actor: "cli:uid\(getuid())"), as: UTF8.self)
            }
            if runner.plugin(format: format?.id, hook: "install") == nil, !plugins.isEmpty {
                note("没有插件覆盖 \(format?.id ?? "这个种类") 的 install 钩子，下面是默认步骤")
            }
            let steps = try runner.installSteps(item: item, format: format,
                                                reason: args.flag("reason") ?? "manual", value: value)
            out("步骤（\(item?.name ?? format?.id ?? "?")）：")
            for s in steps { out("  " + s.line(fallbackName: item?.name)) }
            if steps.contains(where: { $0.kind == .input }), let item {
                out("贴回来：printf '…' | keyland set \(item.name) --stdin"
                    + (format.map { " --format \($0.id)" } ?? ""))
            }

        case "health":
            let vault = openVault()
            let runner = PluginRunner(plugins: plugins)
            let items: [Item]
            if let name = args.flag("name") {
                items = [needItem(vault, args, name: name)]
            } else {
                items = try vault.items()
            }
            var values: (Item) -> String? = { _ in nil }
            if args.bool("with-value") {
                // 明文递出去了 —— 审计里记的 actor 是 plugin:health，不是某个 cli:uid
                values = { item in
                    guard let d = try? vault.reveal(item: item, actor: "plugin:health") else { return nil }
                    return String(decoding: d, as: UTF8.self)
                }
            }
            let findings = runner.health(items: items, reason: args.flag("reason") ?? "manual", values: values)
            if findings.isEmpty {
                out("没有插件声明 health 钩子（或者库里没条目）")
                break
            }
            var rows = [["状态", "插件", "条目", "说明"]]
            for h in findings {
                rows.append([h.state.rawValue, h.plugin,
                             h.item.map { "\($0.projectSlug)/\($0.environment)/\($0.name)" } ?? "-",
                             h.detail])
            }
            out(columnar(rows))
            if args.bool("notify") {
                // 命令行这一侧的"通知"就是打印；真通知要跑打包好的 Keyland.app（§6.2）
                var fresh = 0
                for h in findings {
                    guard let n = h.notification, (try? vault.metaValue(n.id)) == nil else { continue }
                    out("通知「\(n.title)」 \(n.body)")
                    try vault.setMeta(n.id, String(Util.now()))
                    fresh += 1
                }
                out(fresh == 0 ? "没有新要提醒的（同一条不刷屏，meta 里记着发过）" : "新提醒 \(fresh) 条")
            }

        case "call":
            let parts = Array(args.positional.dropFirst())
            guard parts.count >= 2 else { fail("用法：keyland plugin call NAME HOOK [--name 条目] [--with-value]") }
            let (name, hook) = (parts[0], parts[1])
            guard PluginManifest.hookNames.contains(hook) else {
                fail("HOOK 只认 \(PluginManifest.hookNames.joined(separator: "/"))")
            }
            let vault = openVault()
            let item: Item? = args.flag("name").map { needItem(vault, args, name: $0) }
            var value: String?
            if args.bool("with-value") {
                guard let item else { fail("--with-value 要给 --name 条目") }
                value = String(decoding: try vault.reveal(item: item, actor: "cli:uid\(getuid())"), as: UTF8.self)
            }
            let raw = try PluginRunner(plugins: plugins).call(plugin: name, hook: hook, item: item,
                                                              reason: args.flag("reason") ?? "manual",
                                                              value: value)
            out(raw.trimmingCharacters(in: .whitespacesAndNewlines))

        case "install":
            // 装插件：市场里的名字（--market OWNER/REPO 指定市场）、zip URL、目录基址或本地目录。
            let what = Array(args.positional.dropFirst()).first ?? { fail("要插件名或来源（zip / 目录 / URL）") }()
            let vault = openVault()
            do {
                let source: String
                var market: String? = args.flag("market")
                var pluginName: String?
                if what.hasPrefix("http") || what.hasPrefix("/") || what.hasPrefix(".") || what.hasSuffix(".zip") {
                    source = what
                } else {
                    let hit = try Markets.find(what, vault: vault)
                    source = hit.source
                    market = hit.plugin.marketID
                    pluginName = hit.plugin.name
                }
                let p = try PluginInstaller.install(from: source, paths: paths,
                                                    force: args.bool("force"),
                                                    pluginName: pluginName, market: market)
                out("装好了：\(p.manifest.name)（\(p.dir.path)）")
                for problem in p.problems { note("注意：\(problem)") }
            } catch let e as KeylandError { fail(e.message) }

        case "rm":
            // 卸载插件（`plugin rm`，别和条目的 `rm` 混）
            let name = Array(args.positional.dropFirst()).first ?? { fail("要插件名（keyland plugin ls）") }()
            do { try PluginInstaller.remove(named: name, paths: paths); out("卸了：\(name)") }
            catch let e as KeylandError { fail(e.message) }

        case "update":
            // 回源更新：有装机记录的逐个对比内容哈希，变了就换（网页"检查更新"同款）
            do {
                let results = try PluginInstaller.update(paths: paths)
                if results.isEmpty { out("没有带装机记录的插件可更新"); break }
                for r in results { out("\(r.name)：\(r.note)") }
            } catch let e as KeylandError { fail(e.message) }

        case "init":
            // 模版脚手架：plugin.json + install/health/gen 三个钩子 + README
            let name = Array(args.positional.dropFirst()).first ?? { fail("要插件名：keyland plugin init my-plugin") }()
            do {
                let dir = try PluginInstaller.scaffold(name: name, label: args.flag("label"))
                out("模版建好了：\(dir.path)")
                out("  改完验一遍：keyland plugin check \(name)")
            } catch let e as KeylandError { fail(e.message) }

        case "marketplace":
            // 市场清单（照 Claude Code 的 marketplace 模式）：add OWNER/REPO | rm | ls
            let msub = Array(args.positional.dropFirst()).first ?? "ls"
            let vault = openVault()
            do {
                switch msub {
                case "add":
                    let id = Array(args.positional.dropFirst(2)).first ?? { fail("要 owner/repo 或 URL") }()
                    let m = try Markets.fetch(id)   // 先验拉得到 marketplace.json，再进清单
                    try Markets.add(id, vault: vault)
                    out("加了市场：\(m.name)（\(m.id)，\(m.plugins.count) 个插件）")
                case "rm":
                    let id = Array(args.positional.dropFirst(2)).first ?? { fail("要 owner/repo 或 URL") }()
                    try Markets.remove(id, vault: vault)
                    out("移除了市场：\(id)")
                default:
                    for id in Markets.registry(vault) { out(id) }
                }
            } catch let e as KeylandError { fail(e.message) }

        case "market":
            // 浏览所有市场里的插件
            let vault = openVault()
            let (markets, errors) = Markets.list(vault)
            var rows = [["NAME", "MARKET", "分类", "说明"]]
            for m in markets {
                for p in m.plugins {
                    rows.append([p.name, m.id, p.category.isEmpty ? "-" : p.category,
                                 String(p.description.prefix(40))])
                }
            }
            if rows.count == 1 { out("市场里没有插件") } else { out(columnar(rows)) }
            for e in errors { note(e) }
        default:
            fail("plugin 子命令不认识：\(sub)（ls / check / steps / health / call / install / rm / update / init / marketplace / market）")
        }

    case "config":
        // 开关都存在库的 meta 里（Settings.swift）：缺省开，老库不用迁移。
        let vault = openVault()
        let key = args.positional.first
        let value = args.positional.count > 1 ? args.positional[1] : nil
        switch (key, value) {
        case (nil, nil):
            out("menu-bar    \(Settings.describe(vault, Settings.menuBarKey))   .app 起来时要不要菜单栏图标")
            out("cloud       \(Settings.describe(vault, Settings.cloudKey))   允不允许往 iCloud 放东西")
            out("update-auto \(Settings.describe(vault, Settings.updateAutoKey))   有新版就自己装好重启")
            out("launch-at-login \(Settings.describe(vault, Settings.launchAtLoginKey, defaultOn: false))   登录时拉起 Keyland（开机启动）")
            out("改：keyland config menu-bar|cloud|update-auto|launch-at-login on|off")
        case (let k?, let v?):
            guard v == "on" || v == "off" else { fail("值只认 on / off：\(v)") }
            if k == "launch-at-login" {
                // 开机启动 = 配置 + 动作（真登录项），不能只写 meta
                try LoginItems.setLaunchAtLogin(vault, on: v == "on", via: LoginItems.fromEnvironment())
                out("launch-at-login = \(v)")
                out(v == "off" ? "  下次登录不再拉起 Keyland（菜单栏那颗开关、设置页也能改）"
                              : "  登录时会拉起 Keyland（系统设置 › 登录项 里看得见、删得掉）")
                break
            }
            let metaKey: String
            switch k {
            case "menu-bar": metaKey = Settings.menuBarKey
            case "cloud": metaKey = Settings.cloudKey
            case "update-auto": metaKey = Settings.updateAutoKey
            default: fail("不认识的开关：\(k)（menu-bar / cloud / update-auto / launch-at-login）")
            }
            try Settings.set(vault, metaKey, on: v == "on")
            out("\(k) = \(v)")
            switch metaKey {
            case Settings.menuBarKey:
                out(v == "off" ? "  下次起 .app 就不显示菜单栏了（keyland config menu-bar on 开回来）"
                              : "  下次起 .app 就有菜单栏了")
            case Settings.updateAutoKey:
                out(v == "off" ? "  有新版只通知（keyland update 手动装）"
                              : "  有新版自动装好并重启（菜单里也能手动点）")
            default:
                out(v == "off" ? "  从现在起不碰 iCloud（sync push / backup --cloud / export --icloud 都只落本地）"
                              : "  从现在起允许往 iCloud 放（sync push 会拷去 iCloud Drive 的 keyland/）")
            }
        default:
            fail("用法：keyland config（看）／ keyland config menu-bar|cloud|update-auto|launch-at-login on|off")
        }
    case "update":
        // 现查 GitHub releases（只读公开列表，不带本机信息）；定期 job 每天也查，
        // update-auto 开着就自己装（Jobs 的 update-check 分支走同一套 Update.install）。
        let checkOnly = args.bool("check") || args.positional.first == "check"
        guard let current = Semver(AgentRouter.version) else { fail("现在的版本号认不出：\(AgentRouter.version)") }
        let result: (upToDate: Bool, latest: UpdateInfo)
        do { result = try UpdateCheck.check(current: current) }
        catch let e as KeylandError { fail(e.message) }
        if result.upToDate {
            out("已是最新（\(current)）")
        } else if checkOnly {
            out("有新版 \(result.latest.tag)（你现在 \(current)）")
            out("  \(result.latest.url)")
            out("  keyland update 就地装好并重启")
        } else {
            do {
                try Update.install(current: current, appPath: args.flag("app")) { note($0) }
            } catch let e as KeylandError { fail(e.message) }
            catch { fail("更新没装上：\(error)") }
            out("装好了（\(result.latest.tag)），正在重启")
        }

    case "link":
        // 一个 .app 就够了：CLI 就是 app 里那份二进制。不给 PATH 就自动挑目录链进 PATH
        // （/usr/local/bin → ~/.local/bin + ~/.zshrc 幂等补行）；给 PATH 就按说的链。
        if args.positional.isEmpty {
            let st = CLIPath.ensure()
            if st.ok { out(st.message) } else { fail(st.message) }
            return
        }
        let dest = (args.positional.first! as NSString).expandingTildeInPath
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: dest) || (try? fm.destinationOfSymbolicLink(atPath: dest)) != nil
        if exists {
            let existing = (dest as NSString).resolvingSymlinksInPath
            if existing == me {
                out("\(dest) 已经指着我了")
            } else if args.bool("force") {
                try fm.removeItem(atPath: dest)
                try fm.createSymbolicLink(atPath: dest, withDestinationPath: me)
                out("软链好了：\(dest) → \(me)（覆盖了原来指向 \(existing) 的那个）")
            } else {
                fail("\(dest) 已经存在且不是我（指向 \(existing)）。要覆盖加 --force，或者给个别的位置：keyland link ~/bin/kl")
            }
        } else {
            try? fm.createDirectory(at: URL(fileURLWithPath: dest).deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: dest, withDestinationPath: me)
            out("软链好了：\(dest) → \(me)")
        }
        // 链完还得敲得出来：目录不在 PATH 里，软链存在也白搭（实测有人装完就 `command not found`）
        let dir = (dest as NSString).deletingLastPathComponent
        let onPath = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { NSString(string: String($0)).expandingTildeInPath }
            .contains { NSString(string: $0).standardizingPath == NSString(string: dir).standardizingPath }
        if !onPath {
            note("\(dir) 不在 PATH 里，`keyland` 还敲不出来 —— 二选一：")
            note("  加进 shell 配置：echo 'export PATH=\"\(dir):$PATH\"' >> ~/.zshrc")
            note("  或换个 PATH 里的目录：keyland link /usr/local/bin/keyland")
        }

    case "ui":
        let sub = args.positional.first ?? "dump"
        if sub == "notify" {
            // 只有 bundle 里的进程问得出这个问题，所以入口是 app 里那份可执行文件，不是终端里那个
            NotifyCheck.run(send: args.bool("send"))
        }
        if sub == "page" {
            // 管理页（浏览器）：`#token=…` 走 URL fragment —— 不进服务器日志，浏览器里才用得到。
            let vault = openVault()
            guard let port = (try? vault.agentPort()) ?? nil, port > 0,
                  AgentService.probeTCP(port: port) else {
                fail("agent 没在跑（keyland ui run / keyland serve）")
            }
            guard let bearer = try? vault.apiBearer(), bearer.isEmpty == false else {
                fail("没有 bearer：跑 keyland init")
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["http://127.0.0.1:\(port)/manage#token=\(bearer)"]
            try p.run()
            out("http://127.0.0.1:\(port)/manage")
        }
        if sub == "run" {
            // 菜单栏就是 serve 的宿主（§2）：一个进程里既有三条 accept 线程也有 NSStatusItem。
            let logPath = attachLogFile(args.flag("log-file"))
            guard let rt = startRuntime(portFlag: args.flag("port")) else {
                fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）。"
                     + "菜单栏要独占它：先 keyland agent uninstall，或者只跑菜单栏、别再跑 headless serve")
            }
            if !Settings.isOn(rt.vault, Settings.menuBarKey) {
                // 菜单栏关着（keyland config menu-bar on 开回来）：当 serve 跑，不留图标。
                // 一个 .app 两种用法都由它承担：要看图标就开着，当常驻 agent 就关着。
                note("菜单栏是关的（keyland config menu-bar on 打开），这会只跑 agent：\(AgentService.loopbackURL(port: rt.service.boundPort))")
                let tick = tickSeconds(args.flag("tick"))
                try rt.service.onWork { try rt.jobs.prepare() }
                attachJobTick(rt.jobs, service: rt.service, interval: tick, logPath: logPath)
                rt.service.handleSignals()
                rt.service.run()
                detachJobTick()
                return
            }
            let ttl = Int(args.flag("copy-ttl") ?? "15") ?? -1
            guard ttl >= 0 else { fail("--copy-ttl 要的是秒数（0 = 不清剪贴板）") }
            let controller = MenuBarController(vault: rt.vault, keyring: rt.keyring, service: rt.service,
                                              dataDir: paths.dir, copyTTL: ttl, loginItem: LoginItems.fromEnvironment())
            // 这两行是状态不是数据，走 note：双击起来的 app 没有 stdout，走 out 就等于没写
            note("菜单栏起来了：\(AgentService.loopbackURL(port: rt.service.boundPort))　UDS \(paths.agentSocketURL.path)")
            note("图标在屏幕右上角；Ctrl-C 或菜单里「退出」停。SSH_AUTH_SOCK：eval \"$(keyland ssh-sock --print-env)\"")
            let tick = tickSeconds(args.flag("tick"))
            try rt.service.onWork { try rt.jobs.prepare() }
            attachJobTick(rt.jobs, service: rt.service, interval: tick, logPath: logPath)
            // 通知通不通由菜单自己那一行检测显示（允许 / 被关 / 没问过 / 没打包四种都分开写），
            // 不再在这里塞固定文案：§6.2 不许静默 no-op，而"没打包"只是四种原因里的一种。
            // Ctrl-C / kill 也要走 stop()，别留下没人听的 socket（和 serve 同一个理由）
            rt.service.handleSignals()
            Thread.detachNewThread { rt.service.run(); rt.service.stop() }
            controller.start()   // 主线程交给 AppKit，一直不返回
            detachJobTick()
        } else if sub == "smoke" {
            // 渲染层的验收口。菜单栏的东西平时只能靠眼睛，而这个进程可能连屏幕录制权限都没有
            // （CI 里更是没屏幕）：smoke 把同样的动作脚本化 —— 填搜索框、弹菜单、点某一行 ——
            // 然后把 NSMenu 打成文本、把剪贴板与审计留给外面的命令去查。
            guard let rt = startRuntime(portFlag: args.flag("port")) else {
                fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）")
            }
            let ttl = Int(args.flag("copy-ttl") ?? "15") ?? -1
            guard ttl >= 0 else { fail("--copy-ttl 要的是秒数（0 = 不清剪贴板）") }
            let stay = Int(args.flag("stay") ?? "0") ?? -1
            guard stay >= 0 else { fail("--stay 要的是秒数（菜单开着等多久再退，给截图用）") }
            let controller = MenuBarController(vault: rt.vault, keyring: rt.keyring, service: rt.service,
                                              dataDir: paths.dir, copyTTL: ttl, loginItem: LoginItems.fromEnvironment())
            let q = args.flag("query")
            let click = args.flag("click")
            let open = args.bool("open")
            let printMenu = args.bool("print-menu")
            controller.start {
                if let q { controller.setQuery(q) }
                if let click {
                    out("点 \(click)：" + (controller.clickRow(named: click) ? "已触发" : "菜单里没有这一行"))
                }
                // 退出路径收进 finish：dump 要等通知状态问回来才打，问回来之前就 terminate
                // 那次回话就丢了 —— `--print-menu --copy-ttl 0` 必丢，dump 整个不见（实测）
                let finish: () -> Void = {
                    if open {
                        // 菜单一弹开 AppKit 就进模态事件跟踪，`asyncAfter` 不跑，所以后头这几步都
                        // 得挂 common 模式的 timer；`openMenu()` 自己会卡在模态里，直到那个
                        // terminate 的 timer 把它收场。hold 的秒数就是留给外面 screencapture 的窗口。
                        let hold = max(stay, 2)
                        controller.delay(0.5) { out("搜索框拿到键盘：\(controller.searchIsFocused())") }
                        controller.delay(Double(hold)) { controller.terminate() }
                        controller.openMenu()
                    } else if ttl > 0 {
                        // 进程点完就退的话，剪贴板那个定时清理根本没机会跑 —— 活着等它落刀
                        controller.delay(Double(ttl) + 1) { controller.terminate() }
                    } else {
                        controller.terminate()
                    }
                }
                if printMenu {
                    // 先等通知状态问回来再打，否则 dump 里那一行有没有全看运气
                    controller.refreshNotifyStatus {
                        out("菜单（未弹开）：\n" + controller.menuDump())
                        finish()
                    }
                } else {
                    finish()
                }
            }
            out("smoke 停了")
        } else if sub == "dump" || args.positional.isEmpty {
            // 菜单栏的 view-model。GUI 没起来时也能看：这就是「列表 / 搜索 / 到期」三件事的
            // 无头验收口（§6.2）—— CI 里没屏幕，靠它判 UI 逻辑对不对。
            let vault = openVault()
            let now = args.flag("now").flatMap { Int($0) } ?? Util.now()
            if let raw = args.flag("now"), Int(raw) == nil { fail("--now 要的是 unix 秒：\(raw)") }
            // --ssh 才问 ssh 状态：SSHKeyring.status() 会顺手把过了 TTL 的 unlock 收掉
            // （跟 agent 的周期清理是同一个函数），所以不加 flag 就不碰那部分状态。
            let keyring = args.bool("ssh") ? VaultKeyring(vault: vault) : nil
            let model = try MenuModel.build(vault: vault, keyring: keyring, now: now,
                                           query: args.flag("query"))
            if args.bool("json") {
                out(String(decoding: model.json.serialized(pretty: true), as: UTF8.self))
            } else {
                out(model.text)
            }
        } else {
            fail("ui 只认 dump / run / smoke（keyland help）")
        }

    default:
        fail("命令不认识：\(command)（keyland help）")
    }
}

firstRunFromFinder()
do {
    try dispatch()
} catch let e as KeylandError {
    fail(e.message)
} catch {
    fail("\(error)")
}
