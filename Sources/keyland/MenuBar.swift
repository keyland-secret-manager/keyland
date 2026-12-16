import AppKit
import KeylandCore

/// 搜索框。放在菜单第一项的 view 里，是菜单栏工具惯用的那招；Esc 得先清关键字、再关菜单，
/// 不然手指停在搜索框上就只能点别处。
private final class MenuSearchField: NSSearchField {
    /// 清关键字之后要叫的人（controller）。不走 NotificationCenter：
    /// 自己 post 一条 textDidChange 未必能回到 delegate，太看运气。
    var onClear: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        if !stringValue.isEmpty {
            stringValue = ""
            onClear?()
            return
        }
        super.cancelOperation(sender)
    }
}

/// 菜单栏的渲染层。"显示什么"全在 `KeylandCore.MenuModel`（§6.2）——列表、搜索、到期的判定
/// 都在那儿，`keyland ui dump` 打的就是同一份数据；这个文件只干非 AppKit 不行的两件事：
/// 把结构摆成 `NSMenuItem`、写剪贴板。
final class MenuBarController: NSObject, NSMenuDelegate, NSSearchFieldDelegate, NSApplicationDelegate {
    private let vault: Vault
    /// 开机启动开关（配置）用。宿主注入 —— 跟设置页 PATCH 同一个源。
    private let loginItem: (any LoginItemControlling)?
    private let keyring: VaultKeyring
    private let service: AgentService
    private let dataDir: URL
    /// 复制出去的东西多少秒后清掉；0 = 不清
    private let copyTTL: Int

    private var statusItem: NSStatusItem?
    /// 状态格那张图是哪一档来的（bundle 里的 template / SF Symbol / 一个字符）。
    /// 菜单栏图标在刘海机型上会被挤进溢出区，截图拍不到 —— 这行是唯一能验它画的是什么的地方。
    private var statusIconSource = "还没装"
    /// 分享面板得留引用：出作用域就释放，面板一闪就没了。
    private var sharePicker: NSSharingServicePicker?
    private let search = MenuSearchField()
    /// 搜索框的容器：NSMenu 里的自定义 view 贴死菜单边，两侧各留 12pt 得自己做。
    private let searchWrap = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
    /// `keyland` 命令进没进 PATH（app 起来就自动链；菜单里有问题才显示行动行）
    private var cliStatus = CLIPath.Status(path: nil, message: "", ok: true)
    private var query: String?
    private var lastPort: UInt16 = 0
    /// 环境性的提示（比如"这台跑不了通知"），摆在页脚下面、灰着不能点。
    /// 不是库里的数据，所以不进 `MenuModel`，由起菜单的人塞进来。
    var notices: [String] = []

    /// "通知检测"那一行：允许 / 被关 / 没问过 / 压根没打包。每次打开菜单后台刷一次，
    /// 显示的是上一次问到的结果（问系统是异步的，不能让菜单等它）。
    private var notifyLine: String?

    /// 社区约定：剪贴板管理器看到这一条就知道"这是密码，别归档、别同步"
    /// （unindented.org 2009 年那篇 pasteboard 文章起的惯例，KeePassXC/1Password 都写它）
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// 二进制值走 `public.data`（`NSPasteboard.PasteboardType` 上没有 `.data` 这个成员）
    private static let dataType = NSPasteboard.PasteboardType("public.data")

    init(vault: Vault, keyring: VaultKeyring, service: AgentService, dataDir: URL, copyTTL: Int,
         loginItem: (any LoginItemControlling)? = nil) {
        self.vault = vault
        self.loginItem = loginItem
        self.keyring = keyring
        self.service = service
        self.dataDir = dataDir
        self.copyTTL = copyTTL
        super.init()
    }

    // MARK: - 起

    /// 装菜单栏图标并接管主线程 runloop。agent 那三条 accept 线程已经在别的线程上跑了。
    /// `afterLaunch` 在 runloop 转起来之后跑一次 —— `ui smoke` 用它把菜单弹开、填搜索框、
    /// 点某一行，好让渲染层在没有屏幕录制权限时也能被验（不是隐藏开关，是 `--help` 里的命令）。
    func start(afterLaunch: @escaping () -> Void = {}) {
        let app = NSApplication.shared
        app.delegate = self
        // .accessory = 没有 Dock 图标、不在 ⌘Tab 里，只有菜单栏那一个位置。
        // 从 .app 起的话 Info.plist 里还有 LSUIElement，两道保险不冲突。
        app.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // 菜单栏那格用设计稿里单色的那份（icons/icon-simple.svg → Resources/MenuBarIcon.png，打包时画）：
        // template 图只有 alpha 说了算，深浅色系统自己染。裸二进制没有 bundle Resources，退回 SF Symbol，
        // 再退到一个字符 —— 三档都不能让菜单栏那一格空着。
        if let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.isTemplate = true
            img.size = NSSize(width: 22, height: 22) // 原来 18pt，用户嫌比别家小 —— 大一码
            item.button?.imageScaling = .scaleProportionallyUpOrDown
            item.button?.image = img
            statusIconSource = "MenuBarIcon.png（template，放大 1.35×）"
        } else if let base = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: "keyland"),
                  let img = base.withSymbolConfiguration(.init(pointSize: 15, weight: .semibold)) {
            item.button?.image = img
            statusIconSource = "SF Symbol key.horizontal.fill 15pt/semibold（没有 bundle Resources：裸二进制里正常）"
        } else {
            item.button?.title = "⚿"   // 老系统上没这个 symbol 时的兜底
            statusIconSource = "⚿ 字符"
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        refreshNotifyStatus()   // 预问一次，免得第一次打开时那一行是空的
        statusItem = item
        cliStatus = CLIPath.ensure()

        search.frame = NSRect(x: 12, y: 3, width: 216, height: 22)
        searchWrap.addSubview(search)
        search.placeholderString = "搜索条目"
        search.focusRingType = .none
        search.delegate = self
        search.onClear = { [weak self] in self?.query = nil }
        search.target = self
        search.action = #selector(noop(_:))   // 有 action 才会把回车交给我们，而不是关掉菜单

        populate(menu)
        DispatchQueue.main.async(execute: afterLaunch)
        app.run()
    }

    /// 把菜单弹开（等价于鼠标点图标）。
    func openMenu() {
        statusItem?.button?.performClick(nil)
    }

    /// 填搜索框并立刻重排 —— 走的就是打字时那条 `controlTextDidChange` 的路。
    func setQuery(_ text: String?) {
        search.stringValue = text ?? ""
        query = (text?.isEmpty ?? true) ? nil : text
        if let menu = statusItem?.menu { populate(menu) }
    }

    /// 按条目名点某一行（复制它的值）。返回 false = 菜单里没有这一行。
    @discardableResult
    func clickRow(named name: String) -> Bool {
        guard let menu = statusItem?.menu else { return false }
        for (i, it) in menu.items.enumerated() {
            if (it.representedObject as? RowTag)?.name == name {
                // ssh 行是二级菜单 —— 点"复制公钥"（子项第一个）就是最常用的那下
                if let sub = it.submenu {
                    if !sub.items.isEmpty { sub.performActionForItem(at: 0) }
                } else {
                    menu.performActionForItem(at: i)
                }
                return true
            }
            // 普通动作行（开机启动这类开关）按标题点：smoke 要能点到菜单里的开关
            if it.representedObject == nil && it.title == name && it.action != nil {
                menu.performActionForItem(at: i)
                return true
            }
        }
        return false
    }

    /// 把当前 NSMenu 打成文本。没有屏幕录制权限时，这是唯一看得见渲染层产物的办法：
    /// 标题、禁不禁用、有没有图标、副标题什么颜色。`ui smoke --print-menu` 用它。
    func menuDump() -> String {
        guard let menu = statusItem?.menu else { return "(还没有菜单)" }
        var lines: [String] = ["状态格 图标：\(statusIconSource)"]
        lines.append("搜索框 \(Int(searchWrap.frame.width))pt（fitSearchWidth 按最宽行估的）")
        for it in menu.items {
            if it.isSeparatorItem { lines.append("  --"); continue }
            var marks: [String] = []
            if it.state == .on { marks.append("✓") }
            if !it.isEnabled { marks.append("禁用") }
            if it.view != nil { marks.append("view:\(type(of: it.view!))") }
            if it.isAlternate { marks.append("⌥ 备选") }
            if it.image != nil { marks.append("有图标") }
            let mark = marks.isEmpty ? "" : "  {" + marks.joined(separator: ",") + "}"
            lines.append("  \(it.title)\(mark)")
        }
        return lines.joined(separator: "\n")
    }

    /// 菜单弹开之后 AppKit 进的是模态事件跟踪，`DispatchQueue.main.asyncAfter` 那套不跑
    /// （主队列只在 default 模式上泵主队列）。菜单开着时还要做事，只能挂 RunLoop 的 common 模式。
    func delay(_ seconds: Double, _ body: @escaping () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in body() }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 搜索框有没有真的拿到键盘焦点。`menuWillOpen` 里那一下 async 是必须的，
    /// 但要能证明它生效，光看代码不算。
    func searchIsFocused() -> Bool {
        guard let window = search.window else { return false }
        // 正在编辑的文本框，firstResponder 是它的 field editor（一块 NSTextView），不是控件本身
        return window.firstResponder === search || window.firstResponder === search.currentEditor()
    }

    func terminate() {
        // 菜单开着时得先把事件跟踪掐掉，不然退不干净
        statusItem?.menu?.cancelTracking()
        NSApp.terminate(nil)
        // 兜底：从终端裸起的进程没有 bundle，退出的 AppleEvent 未必送得到（`ui smoke` 不带
        // --open 时就是这么挂住不退的），`.accessory` 又没有窗口可关。common 模式的 timer 在
        // 菜单的模态跟踪里也跑，一秒钟后直接收摊：这个进程没有窗口状态要保存，agent 线程
        // 跟着进程一起没，SQLite 的 WAL 本来就是崩溃安全的。
        delay(1.0) { exit(0) }
    }

    @objc private func noop(_ sender: Any?) {}

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        // 撤 socket 与 port 文件；漏了这一步就留下一个没人听的 socket（§6.1 收尾那段）
        service.stop()
    }

    // MARK: - NSMenuDelegate

    /// 打开菜单那一刻重建 —— 这就是唯一的刷新时机（§6.2），不轮询也不监听文件。
    /// 问一次系统的通知状态：这次问到的，下次打开就显示。菜单不能等系统回话（那是异步的），
    /// 所以第一遍靠 `start()` 里那次预问。`then` 在文案落定之后跑 —— `ui smoke` 靠它把这一行
    /// 打进 dump，而不是赌异步什么时候回。
    func refreshNotifyStatus(_ then: @escaping () -> Void = {}) {
        let before = notifyLine
        CenterNotifier.line { [weak self] text in
            guard let self else { then(); return }
            self.notifyLine = text
            // 文案变了就重画用户看到的那一个 NSMenu：`populate` 在 `start()` 里跑得比这次回话早，
            // 不重画这一行就永远进不去菜单（`menuDump` 读的也是同一个实例）。
            if before != text, let menu = self.statusItem?.menu { self.populate(menu) }
            then()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshNotifyStatus()
        populate(menu)
        // 菜单窗口是刚建的，view 的 window 要到下一轮才有；不等这一步就得点一下才聚焦。
        // 而且只能挂 common 模式的 timer：紧接着就是模态事件跟踪，asyncAfter 在那儿根本不跑
        // （`ui smoke` 一开始就是在这儿抓到假的 false 的）。
        delay(0.05) { [weak self] in
            guard let self else { return }
            self.search.window?.makeFirstResponder(self.search)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        query = trimmed(search.stringValue)
        // 打字时原地重建。搜索框那个 view 一直是同一个实例，所以第一响应人不会被顶掉。
        if let menu = statusItem?.menu { populate(menu) }
    }

    private func trimmed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: - 摆菜单

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        lastPort = service.boundPort

        menu.addItem(viewItem(searchWrap))
        menu.addItem(.separator())

        // 读库必须排在 agent 的串行队列上：Vault 不加锁（§6.2）
        // 闭包得写全 Result 的类型：`rethrows` 的多语句闭包推不出 `.success` 是谁
        let built: Result<MenuModel, Error> = service.onWork {
            do { return .success(try MenuModel.build(vault: vault, keyring: keyring, query: query)) }
            catch { return .failure(error) }
        }

        switch built {
        case .failure(let e):
            let bad = NSMenuItem(title: "读不到库：\(e)", action: nil, keyEquivalent: "")
            bad.isEnabled = false
            menu.addItem(bad)
        case .success(let m):
            if !m.expiring.isEmpty {
                menu.addItem(header("将到期 / 已过期"))
                for row in m.expiring { addRow(row, to: menu) }
                menu.addItem(.separator())
            }
            if m.groups.isEmpty {
                let none = NSMenuItem(title: m.query == nil ? "库里没有条目" : "没有匹配的条目",
                                      action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            for g in m.groups {
                menu.addItem(header(g.projectName))
                for row in g.rows { addRow(row, to: menu) }
            }
            menu.addItem(.separator())
            if m.sshLocked > 0 {
                let hint = NSMenuItem(title: "SSH 有 \(m.sshLocked) 条不能签（keyland unlock NAME）",
                                      action: nil, keyEquivalent: "")
                hint.isEnabled = false
                menu.addItem(hint)
            }
            let foot = NSMenuItem(title: "\(m.matchedItems)/\(m.totalItems) 条 · agent 127.0.0.1:\(lastPort)",
                                  action: nil, keyEquivalent: "")
            foot.isEnabled = false
            menu.addItem(foot)
        }

        if let line = notifyLine {
            let hint = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        for n in notices {
            let hint = NSMenuItem(title: n, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(item("新建 SSH 密钥…", #selector(newSSHKey(_:))))
        menu.addItem(item("管理页面…", #selector(openManagePage(_:))))
        menu.addItem(item("使用指南…", #selector(openGuide(_:))))
        menu.addItem(item("打开数据目录", #selector(openDataDir(_:))))
        if !cliStatus.ok { menu.addItem(item("把 keyland 加进 PATH…", #selector(fixCLIPath(_:)))) }
        // 有新版就多一行（点了就地装好并重启）；「停用菜单栏」是这个菜单里唯一管自己的开关
        if let up = updateRow() { menu.addItem(.separator()); menu.addItem(up) }
        // 开机启动 = 一等配置开关（库里 meta + 真登录项），跟设置页那颗同一个源
        let liIt = item("开机启动", #selector(toggleLaunchAtLogin(_:)))
        liIt.state = service.onWork { LoginItems.launchAtLoginIsOn(vault, via: loginItem) } ? .on : .off
        menu.addItem(liIt)
        menu.addItem(item("停用菜单栏（下次起生效）", #selector(disableMenuBar(_:))))
        menu.addItem(.separator())
        menu.addItem(item("退出", #selector(quit(_:))))
        fitSearchWidth(menu)
    }

    /// 菜单会被最宽的一行撑开，搜索框固定 240pt 就只占半截（用户截图里框右边一大截空的）。
    /// 按各行实测宽度把框拉到跟菜单同宽。
    private func fitSearchWidth(_ menu: NSMenu) {
        var w: CGFloat = 240
        for it in menu.items {
            let width: CGFloat
            if let at = it.attributedTitle, at.length > 0 {
                width = at.size().width
            } else if !it.title.isEmpty {
                width = (it.title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width
            } else { continue }
            w = max(w, width + 48)   // 菜单项两边的留白
        }
        let total = w.rounded(.up)
        searchWrap.frame = NSRect(x: 0, y: 0, width: total, height: 28)
        search.frame = NSRect(x: 12, y: 3, width: total - 24, height: 22)
    }

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let it = NSMenuItem()
        it.view = view
        return it
    }

    private func header(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return it
    }

    /// 一行条目。点一下 = 把值复制出去（菜单栏里最常被要的动作），值本身不解到屏幕上。
    private func rowItem(_ row: MenuRow) -> NSMenuItem {
        var title = row.name
        if row.environment != Environment.default { title += " · \(row.environment)" }
        let it = NSMenuItem(title: title, action: #selector(copyValue(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = RowTag(id: row.id, name: row.name)
        it.toolTip = "\(row.kind.rawValue) · \(row.projectSlug)/\(row.environment) · \(row.bytes) B" +
            (row.hint.map { " · \($0)" } ?? "")

        // 副标题：到期状态 + ssh 状态 + hint。字号小一号、灰色，看着就是次要信息
        var notes: [String] = []
        if row.expiresAt != nil { notes.append(Expiry.describe(row.expiresAt, now: Util.now())) }
        if row.sshUsable == false { notes.append("不能签：\(row.sshReason ?? "")") }
        if let h = row.hint, !h.isEmpty { notes.append(h) }
        if !notes.isEmpty {
            let a = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            a.append(NSAttributedString(string: "   " + notes.joined(separator: " · "), attributes: [
                .font: NSFont.menuFont(ofSize: 11),
                .foregroundColor: row.expiry == .expired ? NSColor.systemRed : NSColor.secondaryLabelColor,
            ]))
            it.attributedTitle = a
        }
        // 过期条目加个记号：颜色在深浅色菜单里不一定显眼，形状才有把握看见
        if row.expiry == .expired { it.image = symbol("exclamationmark.triangle.fill", NSColor.systemRed) }
        else if row.expiry == .dueSoon { it.image = symbol("clock", NSColor.secondaryLabelColor) }
        // ssh 行 = 二级菜单。**私钥的唯一去向是 ~/.ssh**（不复制、不分享、不送设备）；可分享的只有公钥。
        if row.kind == .sshKey {
            it.action = nil
            let sub = NSMenu()
            sub.autoenablesItems = false
            let entries: [(String, Selector)] = [
                ("复制公钥", #selector(copyPublicOf(_:))),
                ("分享…（公钥）", #selector(sharePublicRow(_:))),
                ("装进 ~/.ssh", #selector(installToDotSSHRow(_:))),
                ("公钥进 iCloud", #selector(installToICloudRow(_:))),
                ("在管理页打开", #selector(openInManage(_:))),
                ("删除…", #selector(deleteRow(_:))),
            ]
            for (t, sel) in entries {
                let mi = NSMenuItem(title: t, action: sel, keyEquivalent: "")
                mi.target = self
                mi.representedObject = RowTag(id: row.id, name: row.name)
                sub.addItem(mi)
            }
            it.submenu = sub
        }
        return it
    }

    /// 菜单里的小图标。`isTemplate = false` 才能保住我们给的 tint（模板图会被菜单染色）。
    private func symbol(_ name: String, _ tint: NSColor) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(paletteColors: [tint])
        let img = base.withSymbolConfiguration(cfg) ?? base
        img.isTemplate = false
        return img
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        return it
    }

    private struct RowTag: Hashable { let id: String; let name: String }

    // MARK: - 动作

    /// 复制条目值。审计走 `actor: "menu"`（§6.2）——`audit` 表里能看出是菜单栏点的还是 CLI。
    @objc private func copyValue(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        let outcome: Result<(Data, String), Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else {
                    throw KeylandError("条目不在了（也许刚被删掉）：\(tag.name)")
                }
                return .success((try vault.reveal(item: item, actor: "menu"),
                                 "\(item.projectSlug)/\(item.environment)/\(item.name)"))
            } catch { return .failure(error) }
        }
        switch outcome {
        case .failure(let e): complain("\(tag.name)：\(e)")
        case .success(let got):
            // 元组模式里不能一半 var 一半 let，所以 label 单独取
            var value = got.0
            publish(value, label: got.1)
            Util.wipe(&value)   // 尽力清一下；§5 说过明文生命周期只是尽力
        }
    }


    @objc private func openDataDir(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(dataDir)
    }

    /// `keyland` 命令不在 PATH 里的那条行动行：点了再试一次。
    @objc private func fixCLIPath(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        cliStatus = CLIPath.ensure()
        complain(cliStatus.message)
        if let menu = statusItem?.menu { populate(menu) }
    }

    @objc private func quit(_ sender: NSMenuItem) {
        // 跟 ui smoke 走同一条退出的路（菜单的模态跟踪得先掐掉）
        terminate()
    }

    // MARK: - 剪贴板

    // MARK: - 分享（⌥ 备选行）
    //
    // 公钥是公开材料，文本直接进分享面板；**私钥只分享导出的文件**，而且两步确认 ——
    // 明文贴进分享面板就是贴进对方应用的剪贴板历史，收不回来。

    /// 一行条目 = 主行走复制；ssh_key 行自带二级菜单（⌥ 备选那套撤了，功能都进子菜单）。
    private func addRow(_ row: MenuRow, to menu: NSMenu) {
        menu.addItem(rowItem(row))
    }

    /// 子菜单「分享…」= **对外分享 = 公钥**（公开材料，随便给）：走分享面板（AirDrop / 备忘录 / 别的应用）。
    @objc private func sharePublicRow(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        statusItem?.menu?.cancelTracking()   // 菜单的模态跟踪里弹面板会死锁
        sharePublic(tag)
    }

    /// 子菜单「删除…」：先认"装出去的副本"（内容哈希一致 = 我们的副本），问要不要一起删；
    /// 用户改过的文件（哈希不一致）永远不碰。**先认后删** —— 条目没了就再也对不了哈希。
    @objc private func deleteRow(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        statusItem?.menu?.cancelTracking()
        let prep: Result<[SSHKey.InstalledCopy], Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else { return .success([]) }
                let value = try vault.reveal(item: item, actor: "menu")
                let parsed = try? SSHKey.parsePrivate(value)
                let pub = (parsed?.publicKeyBlob.flatMap { SSHKey.publicKeyLine(blob: $0, comment: tag.name) }) ?? ""
                return .success(SSHKey.installedCopies(name: tag.name, privatePEM: value, publicLine: pub))
            } catch { return .failure(error) }
        }
        let copies = (try? prep.get()) ?? []
        let mine = copies.filter { $0.matches }
        let alert = NSAlert()
        alert.messageText = "删除 \(tag.name)？"
        var info = "库里这条不可恢复（旧值进 item_history 供审计）。"
        if !copies.isEmpty {
            info += "\n\n装出去的副本：\n" + copies.map {
                "  \($0.matches ? "✓" : "✗") \($0.kind)  \($0.path)" + ($0.matches ? "" : "（内容不一样，不碰）")
            }.joined(separator: "\n")
        }
        alert.informativeText = info
        var purge = false
        if mine.isEmpty {
            alert.addButton(withTitle: "删条目")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        } else {
            alert.addButton(withTitle: "条目和 ✓ 副本一起删")
            alert.addButton(withTitle: "只删条目")
            alert.addButton(withTitle: "取消")
            let resp = alert.runModal()
            guard resp != .alertThirdButtonReturn else { return }
            purge = (resp == .alertFirstButtonReturn)
        }
        let out: Result<[String], Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else { return .success([]) }
                try vault.delete(item: item, actor: "menu")
                if purge {
                    for c in mine { try? FileManager.default.removeItem(atPath: c.path) }
                }
                return .success(purge ? mine.map { $0.path } : [])
            } catch { return .failure(error) }
        }
        switch out {
        case .failure(let e): complain("没删掉：\(e)")
        case .success(let gone):
            flash("删了 \(tag.name)" + (gone.isEmpty ? "" : "，副本 \(gone.count) 份也删了"))
            if let menu = statusItem?.menu { populate(menu) }
        }
    }

    private func sharePublic(_ tag: RowTag) {
        let outcome: Result<String, Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else {
                    throw KeylandError("条目不在了（也许刚被删掉）：\(tag.name)")
                }
                var value = try vault.reveal(item: item, actor: "menu-share")
                defer { Util.wipe(&value) }
                let parsed = try SSHKey.parsePrivate(value)
                guard let blob = parsed.publicKeyBlob,
                      let line = SSHKey.publicKeyLine(blob: blob, comment: item.name) else {
                    throw KeylandError("这把钥匙推不出公钥（老式 PEM？）")
                }
                return .success(line)
            } catch { return .failure(error) }
        }
        switch outcome {
        case .failure(let e): complain("\(tag.name)：\(e)")
        case .success(let line): presentShare(items: [line])
        }
    }


    private func presentShare(items: [Any]) {
        guard let button = statusItem?.button else {
            complain("没有菜单栏按钮，分享面板没有锚点")
            return
        }
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        sharePicker = picker
    }

    // MARK: - 更新提示与菜单栏开关

    /// 有新版就多一行。版本比较和更新检查同一套（Semver）—— 两处规则不一样是最难查的不一致。
    private func updateRow() -> NSMenuItem? {
        let found: (tag: String, url: String)? = service.onWork {
            guard let tag = try? vault.metaValue("update:latest-tag"),
                  let url = try? vault.metaValue("update:latest-url"),
                  let latest = Semver(tag),
                  let cur = Semver(AgentRouter.version), latest > cur
            else { return nil }
            return (tag, url)
        }
        guard let found else { return nil }
        let it = item("更新并重启到 \(found.tag)（现在 \(AgentRouter.version)）", #selector(installUpdate(_:)))
        it.representedObject = found.url
        return it
    }

    /// 有新版那一行：点了就地装并重启（下 zip → 对 SHA256 → 换包；`open` 排在换包后 3 秒）。
    /// 网络+解包在后台线，换完把旧实例收掉 —— 先退干净，新包才起得来。
    @objc private func installUpdate(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        flash("正在下载并校验更新…")
        Thread.detachNewThread { [weak self] in
            do {
                try Update.install(current: Semver(AgentRouter.version)!) { _ in }
                DispatchQueue.main.async { self?.terminate() }
            } catch {
                DispatchQueue.main.async { self?.complain("更新没装上：\(error)") }
            }
        }
    }

    /// 新建 SSH 密钥（菜单里最常被要的"创建"）：问个名字，就地造 ed25519 存进默认项目/dev，
    /// 指纹进提示字段。造完再问一句要不要把公钥行复制走 —— 公钥是公开材料，随便给。
    @objc private func newSSHKey(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        let a = NSAlert()
        a.messageText = "新建 SSH 密钥"
        a.informativeText = "条目名（如 id_github）。造一把 ed25519 存进 default/dev；私钥只活在库里。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "id_github"
        a.accessoryView = field
        a.addButton(withTitle: "造一把")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let rawName = field.stringValue.trimmingCharacters(in: .whitespaces)
        // 留空名字 = OpenSSH 默认名 id_ed25519（重名加 _2）—— issue #8：落盘后 ssh 不用 -i 也命中。
        // 读库走 agent 队列（§6.2），所以名字也在 onWork 里定。
        let done: Result<(fp: String, pub: String, pem: Data, name: String), Error> = service.onWork {
            do {
                var name = rawName
                if name.isEmpty {
                    let existing = try vault.items(slug: "default", environment: Environment.default)
                    name = SSHKey.uniqueName(SSHKey.defaultName(for: .ed25519)) { n in existing.contains { $0.name == n } }
                }
                let made = try SSHKey.generate(.ed25519, comment: "keyland \(name)")
                _ = try vault.addItem(slug: "default", kind: .sshKey, name: name,
                                      value: made.privatePEM, hint: made.fingerprint, actor: "menu")
                return .success((made.fingerprint, made.publicLine, made.privatePEM, name))
            } catch { return .failure(error) }
        }
        switch done {
        case .failure(let e):
            complain("没建成：\(e)")
        case .success(let made):
            let b = NSAlert()
            b.messageText = "造好了 \(made.name)"
            b.informativeText = "\(made.fp)\n\(made.pub)"
            b.addButton(withTitle: "复制公钥")
            b.addButton(withTitle: "写进 ~/.ssh")
            b.addButton(withTitle: "好")
            switch b.runModal() {
            case .alertFirstButtonReturn:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(made.pub, forType: .string)
            case .alertSecondButtonReturn:
                doInstallToDotSSH(name: made.name, pem: made.pem, pub: made.pub)
            default:
                break
            }
            if let menu = statusItem?.menu { populate(menu) }
        }
    }

    /// 打开管理页（浏览器）：地址拼 `#token=…` —— fragment 只在浏览器里用，服务器不记。
    @objc private func openManagePage(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        let got: Result<String, Error> = service.onWork {
            do {
                let port = service.boundPort
                guard port > 0 else { throw KeylandError("agent 没在跑") }
                guard let bearer = try vault.apiBearer(), !bearer.isEmpty else {
                    throw KeylandError("没有 bearer（keyland init）")
                }
                return .success("http://127.0.0.1:\(port)/manage#token=\(bearer)")
            } catch { return .failure(error) }
        }
        switch got {
        case .failure(let e):
            complain("管理页开不了：\(e)")
        case .success(let url):
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        }
    }

    /// 使用指南：开管理页并拉起帮助抽屉（页面认 `help=1`）。
    @objc private func openGuide(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        let got: Result<String, Error> = service.onWork {
            do {
                let port = service.boundPort
                guard port > 0 else { throw KeylandError("agent 没在跑") }
                guard let bearer = try vault.apiBearer(), !bearer.isEmpty else {
                    throw KeylandError("没有 bearer（keyland init）")
                }
                return .success("http://127.0.0.1:\(port)/manage#token=\(bearer)&help=1")
            } catch { return .failure(error) }
        }
        switch got {
        case .failure(let e):
            complain("指南开不了：\(e)")
        case .success(let url):
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        }
    }

    /// 开机启动开关（配置）：动作走真登录项，成功才把选择记进库里的 meta。
    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        let want = sender.state != .on
        let done: Result<Void, Error> = service.onWork {
            do {
                try LoginItems.setLaunchAtLogin(vault, on: want, via: loginItem)
                return .success(())
            } catch { return .failure(error) }
        }
        switch done {
        case .success:
            NSLog("keyland: 开机启动 = %@", want ? "开" : "关") // 可逆开关不弹窗：勾自己会翻
        case .failure(let e): complain("切换失败：\(e)")
        }
        if let menu = statusItem?.menu { populate(menu) }
    }
    @objc private func disableMenuBar(_ sender: NSMenuItem) {
        statusItem?.menu?.cancelTracking()
        let done: Result<Void, Error> = service.onWork {
            do {
                try Settings.set(vault, Settings.menuBarKey, on: false)
                return .success(())
            } catch { return .failure(error) }
        }
        switch done {
        case .failure(let e): complain("没能存下设置：\(e)")
        case .success:
            let alert = NSAlert()
            alert.messageText = "菜单栏已停用"
            alert.informativeText = "下次起 Keyland.app 只跑 agent、不显示图标（常驻开机自启用 keyland agent install）。"
                + "要开回来：keyland config menu-bar on"
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    // MARK: - ssh 行二级菜单的动作

    @objc private func copyPublicOf(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        let out: Result<String, Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else { throw KeylandError("条目不在了：\(tag.name)") }
                let value = try vault.reveal(item: item, actor: "menu")
                let parsed = try SSHKey.parsePrivate(value)
                guard let blob = parsed.publicKeyBlob,
                      let line = SSHKey.publicKeyLine(blob: blob, comment: tag.name) else {
                    throw KeylandError("这把 key 推不出公钥（老式 PEM）")
                }
                return .success(line)
            } catch { return .failure(error) }
        }
        switch out {
        case .failure(let e): complain("公钥没拿到：\(e)")
        case .success(let line): publish(Data(line.utf8), label: "公钥 \(tag.name)")
        }
    }

    @objc private func installToDotSSHRow(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        statusItem?.menu?.cancelTracking()
        let got: Result<(pem: Data, pub: String), Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else { throw KeylandError("条目不在了：\(tag.name)") }
                let value = try vault.reveal(item: item, actor: "menu")
                let parsed = try SSHKey.parsePrivate(value)
                guard let blob = parsed.publicKeyBlob,
                      let line = SSHKey.publicKeyLine(blob: blob, comment: tag.name) else {
                    throw KeylandError("这把 key 推不出公钥（老式 PEM）")
                }
                return .success((value, line))
            } catch { return .failure(error) }
        }
        switch got {
        case .failure(let e): complain("读不到 key：\(e)")
        case .success(let k): doInstallToDotSSH(name: tag.name, pem: k.pem, pub: k.pub)
        }
    }

    /// 装进 ~/.ssh 的统一入口（菜单两处用）。**私钥导入的唯一动作**：
    /// 同一把 = 幂等成功；另一把占名 = 三选（覆盖 / 换名 / 取消），不闷头拒也不闷头盖。
    private func doInstallToDotSSH(name: String, pem: Data, pub: String) {
        let out: Result<SSHKey.DotSSHOutcome, Error> = service.onWork {
            do { return .success(try SSHKey.installToDotSSH(name: name, privatePEM: pem, publicLine: pub)) }
            catch { return .failure(error) }
        }
        switch out {
        case .failure(let e):
            complain("没装进 ~/.ssh：\(e)")
        case .success(let r):
            switch r {
            case .installed(let path, _):
                flash("装进 ~/.ssh 了：\(path)（公钥在 \(path).pub）")
            case .alreadyInstalled(let path):
                flash("已经装着了（同一把）：\(path)")
            case .conflict(let path, let occupant):
                let a = NSAlert()
                a.messageText = "~/.ssh/\(name) 被另一把 key 占着"
                a.informativeText = "占着的是 \(occupant)（\(path)）。覆盖它，还是换个名字装？"
                a.addButton(withTitle: "覆盖")
                a.addButton(withTitle: "换名…")
                a.addButton(withTitle: "取消")
                switch a.runModal() {
                case .alertFirstButtonReturn:
                    _ = try? SSHKey.installToDotSSH(name: name, privatePEM: pem, publicLine: pub, force: true)
                    flash("覆盖了 \(path)")
                case .alertSecondButtonReturn:
                    let f = NSAlert()
                    f.messageText = "换个名字装进 ~/.ssh"
                    f.informativeText = "私钥写进 ~/.ssh/<新名字>（0600）。"
                    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
                    field.stringValue = name + "-1"
                    f.accessoryView = field
                    f.addButton(withTitle: "装")
                    f.addButton(withTitle: "取消")
                    guard f.runModal() == .alertFirstButtonReturn else { return }
                    let nn = field.stringValue.trimmingCharacters(in: .whitespaces)
                    guard !nn.isEmpty, !nn.contains("/"), nn != name else { complain("名字不合法"); return }
                    doInstallToDotSSH(name: nn, pem: pem, pub: pub)
                default:
                    break
                }
            }
        }
    }

    @objc private func installToICloudRow(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        // 云开关照旧把门（issue #3）：关了就不往 iCloud 放，和 API 侧同一条规矩
        guard Settings.isOn(vault, Settings.cloudKey) else {
            complain("云开关是关的（keyland config cloud on 才往 iCloud 放东西）")
            return
        }
        statusItem?.menu?.cancelTracking()
        let out: Result<String, Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else { throw KeylandError("条目不在了：\(tag.name)") }
                let value = try vault.reveal(item: item, actor: "menu")
                let parsed = try SSHKey.parsePrivate(value)
                guard let blob = parsed.publicKeyBlob,
                      let line = SSHKey.publicKeyLine(blob: blob, comment: tag.name) else {
                    throw KeylandError("这把 key 推不出公钥（老式 PEM）")
                }
                return .success(try SSHKey.installPublicToICloud(name: tag.name, publicLine: line))
            } catch { return .failure(error) }
        }
        switch out {
        case .failure(let e): complain("公钥没进 iCloud：\(e)")
        case .success(let path): flash("公钥进 iCloud 了：\(path)")
        }
    }

    @objc private func openInManage(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        statusItem?.menu?.cancelTracking()
        let got: Result<String, Error> = service.onWork {
            do {
                let port = service.boundPort
                guard port > 0 else { throw KeylandError("agent 没在跑") }
                guard let bearer = try vault.apiBearer(), !bearer.isEmpty else {
                    throw KeylandError("没有 bearer（keyland init）")
                }
                // 深链按条目 id 定位（issue #2）：同名不同项目/环境也能点准那一行
                return .success("http://127.0.0.1:\(port)/manage#token=\(bearer)&tab=manage&id=\(tag.id)")
            } catch { return .failure(error) }
        }
        switch got {
        case .failure(let e): complain("管理页开不了：\(e)")
        case .success(let url):
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        }
    }

    /// NSPasteboard 没有"到点自动清"这件事，只能自己定时。判 `changeCount` 是必须的：
    /// 用户在这期间复制了别的东西，我们把人家的心血清掉，比不清更糟。
    private func publish(_ value: Data, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        // 二进制值别硬转字符串：String(bytes:encoding:) 会给出 nil，转了就是静默换字节的坏值
        if let text = String(bytes: value, encoding: .utf8) {
            pb.declareTypes([.string, Self.concealedType], owner: nil)
            pb.setString(text, forType: .string)
        } else {
            pb.declareTypes([Self.dataType, Self.concealedType], owner: nil)
            pb.setData(value, forType: Self.dataType)
        }
        pb.setString("keyland", forType: Self.concealedType)
        let mine = pb.changeCount
        if copyTTL > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(copyTTL)) {
                if pb.changeCount == mine { pb.clearContents() }
            }
        }
        flash("已复制 \(label)（\(value.count) B"
            + (copyTTL > 0 ? "，\(copyTTL) 秒后清掉剪贴板" : "") + "）")
    }

    /// 复制/操作反馈：走**系统通知**（早先在图标上打 ✓ —— 用户不要托盘里塞提示，还多个白点）。
    /// 裸二进制没 bundle id 发不出通知时 PrintNotifier 落日志；图标不再动。
    private func flash(_ message: String) {
        NSLog("keyland: %@", message)
        let notifier: any Notifier = CenterNotifier.available ? CenterNotifier() : PrintNotifier()
        notifier.deliver([NotificationRequest(id: "notify:menu:\(UUID().uuidString)",
                                              title: "keyland", body: message)])
    }

    private func complain(_ message: String) {
        NSLog("keyland: 没做成 %@", message)
        let alert = NSAlert()
        alert.messageText = "没做成"
        alert.informativeText = message
        alert.runModal()
    }
}
