import Foundation
import ServiceManagement

/// 开机启动（登录项）的开关面。设置抽屉里那颗「开机启动」走这里。
///
/// app 里注册的是 **Keyland.app 本身**（`SMAppService.mainApp`，系统设置 › 通用 › 登录项 里
/// 看得见、删得掉 —— DESIGN §7 的「让用户看得见、删得掉」）：登录时把菜单栏连 agent 一起拉起来，
/// 而且注册**不会**现在启动，跟在跑的实例零冲突。
/// launchd plist 那条路（`keyland agent install`）bootstrap 即启动，会跟在跑的 agent 抢锁，
/// 留给纯后台场景，两种别混着开（label 同名，后装的赢，boot 只会有一份）。
public protocol LoginItemControlling: Sendable {
    /// 这个宿主真能不能管登录项。false → 调用方回 501 指路（issue #16：NoLoginItem 也算"没接"）。
    var supported: Bool { get }
    var isEnabled: Bool { get }
    /// 非 nil = 状态有话要说（比如要用户去系统设置批准）
    var note: String? { get }
    func enable() throws
    func disable() throws
}

/// 裸二进制没有 bundle，注册不了登录项 —— 指路，不装死。
public struct NoLoginItem: LoginItemControlling {
    public init() {}
    public var supported: Bool { false }
    public var isEnabled: Bool { false }
    public var note: String? {
        "这个宿主没接登录项：从 Keyland.app 打开管理页才有开关；纯后台开机走 keyland agent install"
    }
    public func enable() throws { throw KeylandError(note!) }
    public func disable() throws {}
}

public struct SMLoginItem: LoginItemControlling {
    public init() {}
    public var supported: Bool { true }
    public var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    public var note: String? {
        SMAppService.mainApp.status == .requiresApproval
            ? "系统设置 › 通用 › 登录项 里要允许 keyland，登录才真的会拉起"
            : nil
    }
    public func enable() throws {
        do { try SMAppService.mainApp.register() }
        catch { throw KeylandError("注册登录项失败：\(error.localizedDescription)") }
    }
    public func disable() throws {
        do { try SMAppService.mainApp.unregister() }
        catch { throw KeylandError("撤登录项失败：\(error.localizedDescription)") }
    }
}

public enum LoginItems {
    /// Keyland.app（含 `keyland link` 软链出来的 CLI —— Bundle 认的是真实路径）= SMAppService；
    /// 其它（.build 里跑着的开发二进制）= NoLoginItem。
    public static func fromEnvironment() -> any LoginItemControlling {
        Bundle.main.bundleIdentifier == "com.keyland.app" ? SMLoginItem() : NoLoginItem()
    }

    /// 开机启动 = 一等配置（库里 meta，`config ls` 看得见）+ 真登录项的动作。
    /// 设置页 PATCH、菜单栏那颗开关都走这一口：动作成功才写配置。没接登录项的宿主直接拒。
    public static func setLaunchAtLogin(_ vault: Vault, on: Bool, via loginItem: (any LoginItemControlling)?) throws {
        guard let li = loginItem else {
            throw KeylandError("这个宿主没接登录项：从 Keyland.app 打开管理页才有开关；纯后台开机走 keyland agent install")
        }
        if on { try li.enable() } else { try li.disable() }
        try Settings.set(vault, Settings.launchAtLoginKey, on: on)
    }

    /// 显示状态：有真登录项看真状态（系统设置里被删了如实显示关），没有才看库里的配置。
    public static func launchAtLoginIsOn(_ vault: Vault, via loginItem: (any LoginItemControlling)?) -> Bool {
        if let li = loginItem { return li.isEnabled }
        return ((try? vault.metaValue(Settings.launchAtLoginKey)) ?? nil) == "on"
    }
}
