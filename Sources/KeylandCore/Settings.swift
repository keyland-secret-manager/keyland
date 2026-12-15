import Foundation

/// 应用开关（库里 meta 的两条小 KV）。缺省都是**开** —— 老库没有这两条时行为跟以前一样。
///
/// - `menu-bar`：`.app` 起来时要不要那格图标。关了就当 agent 跑（HTTP/UDS/ssh 面照常）。
/// - `cloud`：允不允许把东西放 iCloud（`sync push` 的云端拷贝、`backup --cloud`、`export ssh --icloud`）。
///   关了就是彻底不碰 iCloud Drive，这些命令会明说为什么不动手。
///
/// 为什么存库里的 meta 而不是配置文件：这两条都是跟着库走的决定（这个库要不要上云、
/// 这个库要不要图标），换 KEYLAND_HOME 就是另一套设置 —— 和 KEK 按数据目录分区同一个道理。
public enum Settings {
    public static let menuBarKey = "ui:menubar"
    public static let cloudKey = "cloud"
    /// 有新版就自己装好重启（Jobs 的 update-check 分支与菜单那行都看它）。缺省开。
    public static let updateAutoKey = "update:auto"
    /// 开机启动（登录时拉起 Keyland）。缺省**关**：装好不等于要开机自启，让人自己开。
    public static let launchAtLoginKey = "ui:launch-at-login"

    public static func isOn(_ vault: Vault, _ key: String) -> Bool {
        ((try? vault.metaValue(key)) ?? nil) != "off"
    }

    public static func set(_ vault: Vault, _ key: String, on: Bool) throws {
        try vault.setMeta(key, on ? "on" : "off")
    }

    /// `config ls` 里那一列：没设过写"默认开"，不装作用户选过。
    public static func describe(_ vault: Vault, _ key: String, defaultOn: Bool = true) -> String {
        switch (try? vault.metaValue(key)) ?? nil {
        case "on": return "开（你设的）"
        case "off": return "关（你设的）"
        default: return defaultOn ? "开（默认）" : "关（默认）"
        }
    }
}
