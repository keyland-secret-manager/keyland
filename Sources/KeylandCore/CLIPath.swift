import Foundation

/// 把正在跑的这份 `keyland` 二进制放进 PATH —— app 自己的事，不该让人手动 `keyland link`。
///
/// 顺序：`/usr/local/bin`（macOS 默认 PATH 里就有）→ `~/.local/bin`（没有就顺手在
/// `~/.zshrc` 里幂等补一行 `export PATH`，带 `# keyland` 标记，重复跑不会写重）。
/// 已经链着别的 `keyland`（比如自己编的那份）就**不动**，把话说明白 —— 覆盖用户自己的
/// 安排比"命令没有"更难查。
public enum CLIPath {
    public struct Status: Sendable, Equatable {
        /// 链到哪了（已就位时就是那条路径）。
        public let path: String?
        /// 给人看的一行话：链好了 / 本来就在 / 链着别处 / 没链上为什么。
        public let message: String
        public let ok: Bool
        public init(path: String?, message: String, ok: Bool) {
            self.path = path
            self.message = message
            self.ok = ok
        }
    }
    /// 现在 PATH 里的 `keyland` 指向谁（按 shell 的规则：PATH 逐目录找可执行文件）。
    /// 找不到返回 nil；这跟"我们的软链"不是一回事，`ensure` 里分开处理。
    public static func current(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let raw = env["PATH"] else { return nil }
        for dir in raw.split(separator: ":") where !dir.isEmpty {
            var p = String(dir)
            if p == "~" || p.hasPrefix("~/") { p = NSHomeDirectory() + String(p.dropFirst(1)) }
            let cand = (p as NSString).appendingPathComponent("keyland")
            if FileManager.default.isExecutableFile(atPath: cand) { return cand }
        }
        return nil
    }

    /// 确保 `keyland` 在 PATH 里，指向 `me`（缺省 = 正在跑的这份二进制）。
    /// 幂等：已经就位就什么也不做；链着别处就不动、只报告。
    @discardableResult
    public static func ensure(me: String = URL(fileURLWithPath: CommandLine.arguments[0])
                                .resolvingSymlinksInPath().path,
                              env: [String: String] = ProcessInfo.processInfo.environment,
                              testDirs: [String]? = nil,
                              testZshrc: String? = nil) -> Status {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let dirs = testDirs ?? ["/usr/local/bin", home + "/.local/bin"]
        let zshrc = testZshrc ?? home + "/.zshrc"

        // 1) 已经就位？
        if let found = current(env: env) {
            let dest = (try? fm.destinationOfSymbolicLink(atPath: found)) ?? found
            if ((dest as NSString).resolvingSymlinksInPath) == ((me as NSString).resolvingSymlinksInPath) {
                return Status(path: found, message: "已在 PATH：\(found)", ok: true)
            }
            return Status(path: found,
                          message: "PATH 上已有别的 keyland（\(found)），没动它 —— 要换自己删了再点",
                          ok: false)
        }

        // 2) 逐个候选目录链
        var skipped: [String] = []
        for dir in dirs {
            let link = (dir as NSString).appendingPathComponent("keyland")
            if fm.fileExists(atPath: link) { skipped.append("\(link) 已存在"); continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                skipped.append("\(dir) 不存在"); continue
            }
            guard fm.isWritableFile(atPath: dir) else { skipped.append("\(dir) 不可写"); continue }
            do {
                try fm.createSymbolicLink(atPath: link, withDestinationPath: me)
            } catch {
                skipped.append("\(link) 链不上：\(error.localizedDescription)")
                continue
            }
            var message = "已链进 PATH：\(link)"
            // ~/.local/bin 不在 macOS 的默认 PATH 里 —— 补一行，幂等
            if dir == home + "/.local/bin" {
                message += ensureZshrcLine(path: zshrc) ? "（并往 ~/.zshrc 补了 PATH 行；新开终端或 source ~/.zshrc 生效）"
                                                       : "（~/.zshrc 已有 PATH 行）"
            }
            return Status(path: link, message: message, ok: true)
        }
        return Status(path: nil,
                      message: "没链上（\(skipped.joined(separator: "；"))）—— 手动跑：keyland link",
                      ok: false)
    }

    /// 往 zshrc 幂等补 `export PATH="$HOME/.local/bin:$PATH"`（带 `# keyland` 标记）。返回是否真写了。
    @discardableResult
    static func ensureZshrcLine(path: String) -> Bool {
        let line = "export PATH=\"$HOME/.local/bin:$PATH\" # keyland"
        let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        if existing.contains("# keyland") { return false }
        var out = existing
        if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
        out += line + "\n"
        do {
            try out.write(toFile: path, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
