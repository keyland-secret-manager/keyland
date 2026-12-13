import Foundation
import UserNotifications
import KeylandCore

/// `keyland ui notify` 的实现：把"为什么没收到通知"这道最难的题变成一行行能看见的状态。
///
/// 提醒没来有三种完全一样的表现 —— 没打包（没有 bundle id）、打包了但没注册进 LaunchServices、
/// 注册了但用户没点允许。代码都是对的，只能问系统。所以这里就是逐个问：有没有 bundle、
/// 系统认不认这个 bundle id、授权到什么程度、横幅和声音怎么设的。
enum NotifyCheck {
    static func run(send: Bool) -> Never {
        guard CenterNotifier.available else {
            note("这个进程没有 bundle id（\(Bundle.main.bundlePath)），通知中心不受理")
            fail("得在打包好的 app 里跑：Scripts/build-app.sh 打完之后 "
                + "「dist/Keyland.app/Contents/MacOS/keyland ui notify」，或者直接 open 那个 app")
        }
        let center = UNUserNotificationCenter.current()
        guard let st = settings(center) else { fail("系统 5 秒里没回答通知设置（通知中心没在跑？）") }
        out("bundle   \(Bundle.main.bundleIdentifier!)")
        out("授权     \(text(st.authorizationStatus))")
        out("提醒样式 \(text(st.alertStyle))  声音 \(text(st.soundSetting))  标记 \(text(st.badgeSetting))")
        if st.authorizationStatus == .notDetermined {
            out("  没弹过授权框。--send 会要一次（屏幕上会弹框，得有人点「允许」）")
        }
        if st.authorizationStatus == .denied {
            out("  被关了。系统设置 › 通知 › keyland 里打开；命令行改不了这条")
        }
        guard send else {
            out("（--send 发一条真通知验一次；那条走的就是到期提醒同一条路）")
            exit(0)
        }
        let content = UNMutableNotificationContent()
        content.title = "keyland 测试通知"
        content.body = "这条和到期提醒走的是同一条路"
        // 故意用带时间戳的 identifier：到期提醒的去重键是 `meta` 里那套，别被这条测试挤掉
        let req = UNNotificationRequest(identifier: "keyland-selftest-\(Int(Date().timeIntervalSince1970))",
                                        content: content, trigger: nil)
        var failed: String?
        let sem = DispatchSemaphore(value: 0)
        center.add(req) { error in
            failed = error.map { "\($0.localizedDescription)" }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        if let failed { fail("通知没进去：\(failed)") }
        // add 是异步的，立刻 exit 有可能把这一次甩在后面
        Thread.sleep(forTimeInterval: 1)
        out("发出去了（isDelivered 系统不告诉调用方，看得见才算）：没见着就去 系统设置 › 通知 › keyland 看横幅样式")
        exit(0)
    }

    private static func settings(_ center: UNUserNotificationCenter) -> UNNotificationSettings? {
        var got: UNNotificationSettings?
        let sem = DispatchSemaphore(value: 0)
        center.getNotificationSettings { s in got = s; sem.signal() }
        guard sem.wait(timeout: .now() + 5) == .success else { return nil }
        return got
    }

    private static func text(_ s: UNAuthorizationStatus) -> String {
        switch s {
        case .notDetermined: return "没问过用户"
        case .denied: return "用户关了"
        case .authorized: return "允许"
        case .provisional: return "静默允许（进通知中心不进横幅）"
        case .ephemeral: return "允许（临时授权）"
        @unknown default: return "未知(\(s.rawValue))"
        }
    }

    private static func text(_ s: UNAlertStyle) -> String {
        switch s {
        case .none: return "无"
        case .banner: return "横幅"
        case .alert: return "对话框"
        @unknown default: return "未知(\(s.rawValue))"
        }
    }

    private static func text(_ s: UNNotificationSetting) -> String {
        switch s {
        case .notSupported: return "不支持"
        case .disabled: return "关"
        case .enabled: return "开"
        @unknown default: return "未知(\(s.rawValue))"
        }
    }
}

/// 真的通知中心（DESIGN §6.2）。
///
/// `UNUserNotificationCenter` 在没有 bundle id 的进程里根本给不出实例（`bundleProxyForCurrentProcess`
/// 是 nil），所以从终端裸跑的 `keyland ui run` / `keyland serve` 这条就是**不可用** —— 按 §6.2 定的
/// 不做静默 no-op：调用方要么在菜单里明写一行，要么退到 `PrintNotifier`（launchd 下就落在 agent.log）。
/// 真发通知得跑打包好的 Keyland.app（`Scripts/build-app.sh`）。
struct CenterNotifier: Notifier {
    /// 这个进程有没有资格用通知中心。所有入口都先看它，`current()` 在没有 bundle 时是会炸的。
    static var available: Bool { Bundle.main.bundleIdentifier != nil }

    init() {
        guard Self.available else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error {
                    NSLog("keyland: 通知授权没拿到：\(error.localizedDescription)")
                } else {
                    NSLog("keyland: 通知授权 granted=\(granted)")
                }
            }
        }
    }

    /// 菜单栏里那一行"通知检测"的文案：允许/被关/没问过/压根没打包，四种状态分开写。
    /// 异步回话，`done` 在主线程上调。
    static func line(_ done: @escaping (String) -> Void) {
        guard available else {
            done("通知：不可用（这个进程没有 bundle id，提醒只能进日志）")
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let text: String
            switch settings.authorizationStatus {
            case .authorized:
                text = "通知：允许（\(alertText(settings.alertStyle))｜声音 \(settings.soundSetting == .enabled ? "开" : "关")）"
            case .provisional:
                text = "通知：只进通知中心，不弹横幅"
            case .denied, .notDetermined:
                text = "通知：" + (Self.blocker(settings.authorizationStatus) ?? "状态未知")
            @unknown default:
                text = "通知：状态未知"
            }
            DispatchQueue.main.async { done(text) }
        }
    }

    private static func alertText(_ s: UNAlertStyle) -> String {
        switch s {
        case .banner: return "横幅"
        case .alert: return "对话框"
        case .none: return "不显示提醒"
        @unknown default: return "样式未知"
        }
    }

    /// 现在的授权状态。回调式 API 的唯一同步读法；**别在主线程调**（这里是等系统回话）。
    static func snapshot() -> UNNotificationSettings? {
        guard available else { return nil }
        var got: UNNotificationSettings?
        let sem = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().getNotificationSettings { s in got = s; sem.signal() }
        guard sem.wait(timeout: .now() + 5) == .success else { return nil }
        return got
    }

    /// 通知发不出去时该说什么，nil = 能发。**这一条存在理由**：授权框只有第一次会弹，
    /// 错过了（或者 bundle 没注册被系统代拒）系统就把决定记成"关"，之后 `add()` 只是安静地被丢掉
    /// —— 代码全对、日志全干净、用户什么都没收到。§6.2 定的就是不许这样静默。
    static func blocker(_ status: UNAuthorizationStatus) -> String? {
        switch status {
        case .denied:
            return "通知被关了：到期提醒发不出去。系统设置 › 通知与音效 › keyland 里打开"
        case .notDetermined:
            return "还没允许通知：第一次运行弹的那个框要点「允许」，或者去系统设置 › 通知与音效 › keyland 打开"
        case .authorized, .provisional, .ephemeral:
            return nil
        @unknown default:
            return nil
        }
    }

    func deliver(_ requests: [NotificationRequest]) {
        guard Self.available else {
            for r in requests { NSLog("keyland: 通知发不出去（没有 bundle id）：%@｜%@", r.title, r.body) }
            return
        }
        let center = UNUserNotificationCenter.current()
        for r in requests {
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            // identifier 就是 meta 里那个去重键：同一条同一档不会重复堆到通知中心里
            let req = UNNotificationRequest(identifier: r.id, content: content, trigger: nil)
            center.add(req) { error in
                if let error { NSLog("keyland: 通知没发出去：%@", error.localizedDescription) }
            }
        }
        // 授权没到位时上面那些 add 会被系统静默吞掉（不报错），所以自己补一行日志。
        // 后台去问，绝不在这儿等：job 的 tick 线程卡 5 秒不划算。
        DispatchQueue.global(qos: .utility).async {
            guard let settings = Self.snapshot(),
                  let text = Self.blocker(settings.authorizationStatus) else { return }
            for r in requests { NSLog("keyland: %@｜本来要发：%@｜%@", text, r.title, r.body) }
        }
    }
}
