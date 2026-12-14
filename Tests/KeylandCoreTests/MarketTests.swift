import XCTest
@testable import KeylandCore

/// 市场（Claude Code 的 marketplace 模式）与装机/回源更新。
final class MarketTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func tmpDir() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-market-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    /// marketplace.json 的解析：source 四种写法里认三种（npm/git+ 明确报错）。
    func testParseMarketAndResolveSources() throws {
        let json = try JSON.parse(Data("""
        {"name":"示例市场","description":"d","plugins":[
          {"name":"rel","description":"a","source":"./plugins/rel"},
          {"name":"gh","description":"b","source":{"github":"owner/repo/sub"}},
          {"name":"url","description":"c","source":"https://example.com/p/"},
          {"name":"npmish","description":"e","source":"npm:left-pad"}
        ]}
        """.utf8))
        let m = Markets.parseMarket(id: "acme/market", json: json)
        XCTAssertEqual(m.plugins.map { $0.name }, ["rel", "gh", "url", "npmish"])

        XCTAssertEqual(try Markets.resolveSource(m.plugins[0]),
                       "https://raw.githubusercontent.com/acme/market/main/plugins/rel/")
        XCTAssertEqual(try Markets.resolveSource(m.plugins[1]),
                       "https://raw.githubusercontent.com/owner/repo/sub/main/")
        XCTAssertEqual(try Markets.resolveSource(m.plugins[2]), "https://example.com/p/")
        XCTAssertThrowsError(try Markets.resolveSource(m.plugins[3]), "npm 源必须明说不支持")
    }

    /// 市场清单存在库 meta 里：加/列/删，缺省市场永远垫底、不给删。
    func testRegistryAddRemove() throws {
        let vault = try Vault(paths: VaultPaths(dir: tmpDir()), keys: StaticKEKProvider(kek: Data(repeating: 7, count: 32)))
        XCTAssertEqual(Markets.registry(vault), [Markets.defaultMarket])
        try Markets.add("acme/market", vault: vault)
        XCTAssertEqual(Markets.registry(vault), ["acme/market", Markets.defaultMarket])
        XCTAssertThrowsError(try Markets.add("acme/market", vault: vault), "重复加要拒")
        XCTAssertThrowsError(try Markets.remove(Markets.defaultMarket, vault: vault), "缺省市场不给删")
        try Markets.remove("acme/market", vault: vault)
        XCTAssertEqual(Markets.registry(vault), [Markets.defaultMarket])
    }

    /// 装→改源→更新 的全流程（本地目录当源）：装机记录 + 内容哈希驱动更新。
    func testInstallRecordAndUpdate() throws {
        // 源 = 仓库里那份 hello-keyland 模版
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("marketplace/plugins/hello-keyland")
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw XCTSkip("跑测试时找不到仓库里的 hello-keyland（#filePath 被搬过？）：\(src.path)")
        }
        let home = tmpDir()
        let paths = VaultPaths(dir: home)

        let p = try PluginInstaller.install(from: src.path, paths: paths, market: "acme/market")
        XCTAssertEqual(p.manifest.name, "hello-keyland")
        let record = PluginInstaller.readRecord(in: p.dir)
        XCTAssertEqual(record?.market, "acme/market")
        XCTAssertNotNil(record?.sha256)

        // 没改源 → 不更新
        var results = try PluginInstaller.update(paths: paths)
        XCTAssertEqual(results.first?.updated, false, "\(results)")

        // 改源（脚本内容变了）→ 回源更新换掉
        let mutable = tmpDir().appendingPathComponent("hello-keyland", isDirectory: true)
        try FileManager.default.copyItem(at: src, to: mutable)
        let p2 = try PluginInstaller.install(from: mutable.path, paths: paths, force: true)
        try "#!/bin/sh\necho '{\"value\":\"v2\"}'\n".write(
            to: mutable.appendingPathComponent("gen.sh"), atomically: true, encoding: .utf8)
        results = try PluginInstaller.update(paths: paths)
        XCTAssertEqual(results.first?.updated, true, "\(results)")
        let after = try String(contentsOf: paths.pluginsDir
            .appendingPathComponent("hello-keyland/gen.sh"), encoding: .utf8)
        XCTAssertTrue(after.contains("v2"), "更新后脚本该是改过的那份")
        _ = p2
    }

    /// 装歪的插件（manifest 坏）拒收；force 才硬来。
    func testBrokenPluginRefused() throws {
        let bad = tmpDir().appendingPathComponent("bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try #"{"name":"bad","label":"x","formats":[],"hooks":{"nope":"x.sh"}}"#
            .write(to: bad.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let paths = VaultPaths(dir: tmpDir())
        XCTAssertThrowsError(try PluginInstaller.install(from: bad.path, paths: paths),
                             "坏 manifest 要拒收")
    }
}
