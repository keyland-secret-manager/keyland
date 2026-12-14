import Foundation

/// 生成方案（token 现造的"配方"）解析。内置的 `Tokens` 只是常见几种，**方案本身走插件** ——
/// 插件声明 `generate` 钩子 + `formats` 就多几种可选。解析顺序：内置能造的 → 插件。
public enum SchemeGen {
    /// 现造一条。内置优先（`Tokens.find(id)` 且本地能造），没有就问插件的 `generate` 钩子。
    public static func generate(_ id: String, runner: PluginRunner) throws -> String {
        if let f = Tokens.find(id) {
            guard f.make != nil else {
                throw KeylandError("\(f.label) 是\(f.issuer.label)，本地造不出来 —— 换个方案或贴现成的")
            }
            return try Tokens.generate(as: id)
        }
        return try runner.generate(format: id)
    }

    /// 页面/CLI 的下拉列表：内置能造的 + 插件 `generate` 钩子声明的（按 id 去重，内置在前）。
    public static func list(runner: PluginRunner) -> [(id: String, label: String, source: String)] {
        var out: [(String, String, String)] = []
        var seen: Set<String> = []
        for f in Tokens.all where f.make != nil {
            out.append((f.id, f.label, "内置"))
            seen.insert(f.id)
        }
        for p in runner.plugins where p.usable && p.manifest.hooks["generate"] != nil {
            for fid in p.manifest.formats where !seen.contains(fid) {
                out.append((fid, "\(fid)（插件 \(p.manifest.name)）", "插件"))
                seen.insert(fid)
            }
        }
        return out
    }
}
