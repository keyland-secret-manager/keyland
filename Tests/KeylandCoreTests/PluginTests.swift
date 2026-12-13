import XCTest
@testable import KeylandCore

/// 插件钩子（docs/plugins.md）。钉的是用户会察觉的那几件事：装歪了当场报（不静默跑）、
/// 超时杀、退出码带着 stderr 尾巴报、明文不递出去除非明说、默认步骤说得出去哪儿、
/// 健康检查的结果走通知且不刷屏。钩子真的跑子进程（/bin/sh），不 mock —— 协议就长在
/// stdin/stdout 上，mock 掉等于什么都没测。
final class PluginTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 31) })

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    // MARK: - 夹具

    private func tempDir() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-plugin-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        return dir
    }

    /// 建一个插件目录：manifest 原样写进去，scripts 是 相对路径 → 文件内容（自动 +x）。
    @discardableResult
    private func makePlugin(named name: String, manifest: String,
                            scripts: [String: String] = [:], in root: URL) -> URL {
        let dir = root.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? manifest.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        for (rel, body) in scripts {
            let file = dir.appendingPathComponent(rel)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? body.write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return dir
    }

    /// 常用的最小 manifest：一个 install 钩子。
    private func manifest(hooks: String = #""install": "install.sh""#,
                          extra: String = "") -> String {
        """
        {"name":"demo","label":"演示","formats":[],"hooks":{\(hooks)}\(extra)}
        """
    }

    private func runner(_ root: URL) -> PluginRunner {
        PluginRunner(plugins: [Plugins.load(dir: root.appendingPathComponent("demo"))])
    }

    // MARK: - manifest 与形态

    func testGoodPluginLoads() throws {
        let root = tempDir()
        makePlugin(named: "demo", manifest: manifest(), scripts: ["install.sh": "#!/bin/sh\necho '{\"steps\":[{\"kind\":\"note\",\"label\":\"hi\"}]}'\n"], in: root)
        let p = Plugins.load(dir: root.appendingPathComponent("demo"))
        XCTAssertTrue(p.usable, "好的插件不该有 problem：\(p.problems)")
        XCTAssertEqual(p.manifest.name, "demo")
        XCTAssertEqual(p.manifest.timeout, PluginManifest.defaultTimeout)
        XCTAssertEqual(p.manifest.hooks["install"], "install.sh")
        XCTAssertTrue(p.covers(format: "github-pat"), "没声明 formats = 不挑种类")
    }

    func testBrokenPluginsReportProblems() throws {
        let root = tempDir()
        // A：名字不合规矩、和目录不一致、越界路径、不认识的钩子名
        makePlugin(named: "demo",
                   manifest: """
                   {"name":"Demo","hooks":{"install":"../outside.sh","call":"x.sh"}}
                   """,
                   in: root)
        let a = Plugins.load(dir: root.appendingPathComponent("demo"))
        XCTAssertFalse(a.usable)
        let allA = a.problems.joined(separator: "｜")
        XCTAssertTrue(allA.contains("不一致"), "名字和目录不一致要报：\(allA)")
        XCTAssertTrue(allA.contains("不合规矩"), allA)
        XCTAssertTrue(allA.contains(".."), "越界路径要报：\(allA)")
        XCTAssertTrue(allA.contains("不认识的钩子"), "hooks 里的 call 不是合法钩子名：\(allA)")
        // B：脚本没可执行位、脚本压根不存在
        makePlugin(named: "demo2",
                   manifest: """
                   {"name":"demo2","hooks":{"install":"noexec.sh","health":"gone.sh"}}
                   """,
                   scripts: ["noexec.sh": "#!/bin/sh\ntrue\n"], in: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: root.appendingPathComponent("demo2/noexec.sh").path)
        let b = Plugins.load(dir: root.appendingPathComponent("demo2"))
        XCTAssertFalse(b.usable)
        let allB = b.problems.joined(separator: "｜")
        XCTAssertTrue(allB.contains("可执行位"), "没 +x 要报：\(allB)")
        XCTAssertTrue(allB.contains("不存在"), "脚本不见要报：\(allB)")
    }

    func testWorldWritableScriptRefused() throws {
        let root = tempDir()
        makePlugin(named: "demo", manifest: manifest(),
                   scripts: ["install.sh": "#!/bin/sh\ntrue\n"], in: root)
        let script = root.appendingPathComponent("demo/install.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: script.path)
        let p = Plugins.load(dir: root.appendingPathComponent("demo"))
        XCTAssertFalse(p.usable)
        XCTAssertTrue(p.problems.joined().contains("别人也能写"), "\(p.problems)")
    }

    func testDiscoveryOrderAndDuplicate() throws {
        let first = tempDir(), second = tempDir()
        makePlugin(named: "demo", manifest: manifest(), scripts: ["install.sh": "#!/bin/sh\ntrue\n"], in: first)
        makePlugin(named: "demo", manifest: manifest(), scripts: ["install.sh": "#!/bin/sh\ntrue\n"], in: second)
        let paths = VaultPaths(dir: tempDir())
        let found = Plugins.discover(paths: paths, env: ["KEYLAND_PLUGIN_PATH": "\(first.path):\(second.path)"])
        XCTAssertEqual(found.count, 2, "同名的第二个不该静默消失：\(found.map { ($0.manifest.name, $0.problems) })")
        XCTAssertTrue(found[0].usable, "查找顺序在前的那个说了算")
        XCTAssertFalse(found[1].usable)
        XCTAssertTrue(found[1].problems.joined().contains("同名"), "\(found[1].problems)")
    }

    // MARK: - install 步骤

    func testInstallStepsFromPlugin() throws {
        let root = tempDir()
        makePlugin(named: "demo", manifest: manifest(), scripts: ["install.sh": """
        #!/bin/sh
        cat >/dev/null
        echo '{"steps":[{"kind":"open","label":"去签一条","url":"https://example.com/tok"},{"kind":"input","name":"GH"}]}'
        """], in: root)
        let steps = try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil)
        XCTAssertEqual(steps.count, 2)
        XCTAssertTrue(steps[0].line(fallbackName: nil).contains("https://example.com/tok"))
        XCTAssertTrue(steps[1].line(fallbackName: "GH").contains("keyland set GH --stdin"))
    }

    func testInstallStepErrors() throws {
        let root = tempDir()
        let cases: [(String, String)] = [
            (#"{"steps":[]}"#, "空 steps"),
            ("不是 json", "不是 JSON"),
            (#"{"steps":[{"kind":"teleport"}]}"#, "kind 只认"),
            (#"{"steps":[{"kind":"open"}]}"#, "缺 url"),
        ]
        for (body, want) in cases {
            makePlugin(named: "demo", manifest: manifest(),
                       scripts: ["install.sh": "#!/bin/sh\ncat >/dev/null\necho '\(body)'\n"], in: root)
            XCTAssertThrowsError(try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil),
                                 "「\(body)」该报错") { err in
                XCTAssertTrue("\(err)".contains(want), "错误话里要有「\(want)」，实际：\(err)")
            }
            try? FileManager.default.removeItem(at: root.appendingPathComponent("demo"))
        }
    }

    func testHookFailureCarriesStderrTail() throws {
        let root = tempDir()
        makePlugin(named: "demo", manifest: manifest(),
                   scripts: ["install.sh": "#!/bin/sh\ncat >/dev/null\necho '申请入口 404 了' >&2\nexit 3\n"], in: root)
        XCTAssertThrowsError(try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil)) { err in
            let text = "\(err)"
            XCTAssertTrue(text.contains("退出码 3"), text)
            XCTAssertTrue(text.contains("申请入口 404 了"), "stderr 尾巴要进错误话：\(text)")
        }
    }

    func testTimeoutKillsHook() throws {
        let root = tempDir()
        makePlugin(named: "demo",
                   manifest: """
                   {"name":"demo","hooks":{"install":"install.sh"},"timeout":1}
                   """,
                   scripts: ["install.sh": "#!/bin/sh\ncat >/dev/null\nsleep 5\n"], in: root)
        let start = Date()
        XCTAssertThrowsError(try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil)) { err in
            XCTAssertTrue("\(err)".contains("没回来"), "\(err)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "超时得在 1 秒那档杀掉，不是等它 5 秒")
    }

    // MARK: - 明文的门槛

    func testInstallValueGate() throws {
        let root = tempDir()
        makePlugin(named: "demo",
                   manifest: """
                   {"name":"demo","hooks":{"install":"install.sh"},"needs_value":["install"]}
                   """,
                   scripts: ["install.sh": """
                   #!/bin/sh
                   body=$(cat)
                   case "$body" in
                     *sekrit*) echo '{"steps":[{"kind":"note","label":"拿到值"}]}' ;;
                     *) echo '{"steps":[{"kind":"note","label":"没拿到值"}]}' ;;
                   esac
                   """], in: root)
        // 没说给值：不跑钩子，报清楚怎么给
        XCTAssertThrowsError(try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil)) { err in
            XCTAssertTrue("\(err)".contains("--with-value"), "\(err)")
        }
        // 说了给值：跑，且值真的到了 stdin
        let steps = try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: "sekrit")
        XCTAssertEqual(steps.first?.label, "拿到值")
    }

    func testEnvAllowlist() throws {
        let root = tempDir()
        makePlugin(named: "demo", manifest: manifest(), scripts: ["install.sh": """
        #!/bin/sh
        cat >/dev/null
        keys=$(env | sed 's/=.*//' | sort | tr '\\n' ',')
        echo '{"steps":[{"kind":"note","label":"'"$keys"'"}]}'
        """], in: root)
        let steps = try runner(root).installSteps(item: nil, format: nil, reason: "manual", value: nil)
        let keys = try XCTUnwrap(steps.first?.label)
        XCTAssertTrue(keys.contains("KEYLAND_PLUGIN_NAME"), keys)
        XCTAssertTrue(keys.contains("KEYLAND_PLUGIN_HOOK"), keys)
        XCTAssertTrue(keys.contains("KEYLAND_PLUGIN_DIR"), keys)
        XCTAssertTrue(keys.contains("KEYLAND_HOME"), keys)
        XCTAssertFalse(keys.contains("KEYLAND_INSECURE_KEK_FILE"), "文件 KEK 的路径不能流进钩子：\(keys)")
    }

    func testDefaultStepsForProviderFormat() {
        let steps = Plugins.defaultSteps(format: Tokens.githubPAT, itemName: "GH")
        XCTAssertEqual(steps.count, 2)
        let note = steps[0].line(fallbackName: nil)
        XCTAssertTrue(note.contains("GitHub"), note)
        XCTAssertTrue(note.contains("https://github.com/settings/tokens"), "去哪儿要说出来：\(note)")
        XCTAssertEqual(steps[1].kind, .input)
    }

    func testDefaultStepsForLocalFormatIsRotate() {
        let steps = Plugins.defaultSteps(format: Tokens.hex32, itemName: "KEY")
        XCTAssertEqual(steps.count, 1, "本地能造的东西不该再要人贴")
        XCTAssertTrue(steps[0].line(fallbackName: nil).contains("keyland rotate KEY"))
    }

    // MARK: - 健康检查

    private func healthPlugin(_ root: URL, body: String, extra: String = "") {
        makePlugin(named: "demo",
                   manifest: """
                   {"name":"demo","hooks":{"health":"health.sh"}\(extra)}
                   """,
                   scripts: ["health.sh": "#!/bin/sh\ncat >/dev/null\n\(body)\n"], in: root)
    }

    func testHealthStatesAndNotifications() throws {
        let root = tempDir()
        healthPlugin(root, body: #"echo '{"state":"warn","detail":"token 401 了"}'"#)
        let vault = try Vault(paths: VaultPaths(dir: tempDir()), keys: StaticKEKProvider(kek: kekBytes))
        let item = try vault.addItem(slug: "default", kind: .token, name: "GH", value: Data("v".utf8))
        let findings = runner(root).health(items: [item], reason: "manual") { _ in nil }
        XCTAssertEqual(findings.count, 1)
        let h = try XCTUnwrap(findings.first)
        XCTAssertEqual(h.state, .warn)
        XCTAssertEqual(h.detail, "token 401 了")
        let n = try XCTUnwrap(h.notification, "warn 该有通知")
        XCTAssertTrue(n.body.contains("default/dev/GH"), n.body)
        XCTAssertTrue(h.metaKey.contains("warn"), "去重键要带着档位，换档才再提醒：\(h.metaKey)")
        XCTAssertTrue(h.metaKey.contains("token 401 了"), "detail 变了要能重新提醒：\(h.metaKey)")
    }

    func testHealthOkStaysQuiet() throws {
        let root = tempDir()
        healthPlugin(root, body: #"echo '{"state":"ok","detail":"好的"}'"#)
        let vault = try Vault(paths: VaultPaths(dir: tempDir()), keys: StaticKEKProvider(kek: kekBytes))
        let item = try vault.addItem(slug: "default", kind: .token, name: "GH", value: Data("v".utf8))
        let findings = runner(root).health(items: [item], reason: "manual") { _ in nil }
        XCTAssertEqual(findings.first?.state, .ok)
        XCTAssertNil(findings.first?.notification, "ok 不打扰人")
    }

    func testHealthNeedsValueGate() throws {
        let root = tempDir()
        healthPlugin(root, body: """
        echo '{"state":"ok","detail":"有值"}'
        """, extra: #","needs_value":["health"]"#)
        let vault = try Vault(paths: VaultPaths(dir: tempDir()), keys: StaticKEKProvider(kek: kekBytes))
        let item = try vault.addItem(slug: "default", kind: .token, name: "GH", value: Data("v".utf8))
        // 不给值：不跑钩子，warn 说清楚怎么手跑
        let gated = runner(root).health(items: [item], reason: "manual") { _ in nil }
        XCTAssertEqual(gated.count, 1)
        XCTAssertEqual(gated[0].state, .warn)
        XCTAssertTrue(gated[0].detail.contains("--with-value"), gated[0].detail)
        // 给值：跑
        let ran = runner(root).health(items: [item], reason: "manual") { _ in "sekrit" }
        XCTAssertEqual(ran.first?.state, .ok)
    }

    // MARK: - 和 job 的接线

    func testExpiryScanCarriesPluginHealth() throws {
        let root = tempDir()
        healthPlugin(root, body: #"echo '{"state":"error","detail":"webhook 挂了"}'"#)
        let vault = try Vault(paths: VaultPaths(dir: tempDir()), keys: StaticKEKProvider(kek: kekBytes))
        _ = try vault.addItem(slug: "default", kind: .token, name: "GH", value: Data("v".utf8))
        let now = 1_800_000_000
        try vault.ensureJobs(now: now)
        try vault.db.run("DELETE FROM job WHERE kind <> 'expiry-scan'")
        let sink = CollectedNotifier()
        let jobRunner = JobRunner(vault: vault,
                                  backups: BackupStore(paths: VaultPaths(dir: vault.paths.dir), installTag: "test"),
                                  notifier: sink,
                                  prune: { _, _ in [] },
                                  plugins: [Plugins.load(dir: root.appendingPathComponent("demo"))])
        let lines = try jobRunner.tick(now: now)
        XCTAssertTrue(lines.first?.contains("插件健康") == true, "跑完要把插件那侧也报出来：\(lines)")
        XCTAssertEqual(sink.collected.count, 1, "error 该发一条通知")
        XCTAssertTrue(sink.collected[0].body.contains("webhook 挂了"))
        // 再跑一轮：同一条不刷屏
        try jobRunner.tick(now: now + 7 * 3600)
        XCTAssertEqual(sink.collected.count, 1, "同一条不该再发：\(sink.collected)")
    }
}
