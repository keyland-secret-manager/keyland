import XCTest
@testable import KeylandCore

/// 生成方案走插件（`generate` 钩子）：内置 Tokens 优先，插件兜底 —— token 现造的"配方"层。
final class SchemeGenTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func makePlugin(named name: String, manifest: String, scripts: [String: String]) -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-scheme-\(UUID().uuidString)")
        let dir = root.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(root)
        try? manifest.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        for (rel, body) in scripts {
            let file = dir.appendingPathComponent(rel)
            // 脚本是直接 exec 的，得带 shebang（不然 exec format error）
            try? ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return dir
    }

    private func runner(_ dir: URL) -> PluginRunner {
        PluginRunner(plugins: [Plugins.load(dir: dir)])
    }

    func testPluginGenerateHookSuppliesValue() throws {
        let dir = makePlugin(named: "demo",
            manifest: #"{"name":"demo","label":"演示","formats":["acme-token"],"hooks":{"generate":"gen.sh"}}"#,
            scripts: ["gen.sh": #"echo '{"value":"acme-123"}'"#])
        let r = runner(dir)
        XCTAssertEqual(try r.generate(format: "acme-token"), "acme-123")
        // 下拉列表里出现，来源标"插件"
        let list = SchemeGen.list(runner: r)
        XCTAssertTrue(list.contains { $0.id == "acme-token" && $0.source == "插件" }, "\(list)")
    }

    func testSchemeGenPrefersBuiltIn() throws {
        // 内置同名方案优先 —— 插件抢不过（规则：内置能造的就用内置，插件管自定义方案）
        let dir = makePlugin(named: "demo",
            manifest: #"{"name":"demo","label":"演示","formats":["hex32"],"hooks":{"generate":"gen.sh"}}"#,
            scripts: ["gen.sh": #"echo '{"value":"plugin-value"}'"#])
        let v = try SchemeGen.generate("hex32", runner: runner(dir))
        XCTAssertEqual(v.count, 64, "hex32 = 32 字节 = 64 个 hex 字符：\(v)")
        XCTAssertNotEqual(v, "plugin-value")
        // 列表不重复（内置在前，插件同名不再出现）
        let list = SchemeGen.list(runner: runner(dir))
        XCTAssertEqual(list.filter { $0.id == "hex32" }.count, 1)
    }

    func testUnknownSchemeAndBadReplyAreErrors() {
        XCTAssertThrowsError(try SchemeGen.generate("没有的方案", runner: PluginRunner(plugins: [])))
        let dir = makePlugin(named: "demo",
            manifest: #"{"name":"demo","label":"演示","formats":["bad"],"hooks":{"generate":"gen.sh"}}"#,
            scripts: ["gen.sh": #"echo '{"nope":1}'"#])
        XCTAssertThrowsError(try runner(dir).generate(format: "bad"),
                             "generate 钩子不回 {\"value\":…} 必须报错，不许造出空值")
    }
}
