# 路线图

原则:**先把"数据会不会丢"解决掉,再谈好用。** 一个没有备份的密钥库是单点,单点的东西不该先做界面。

## 已完成(都跑绿过,不是"写完就算")

| | 内容 | 怎么验的 |
|---|---|---|
| M0 | 钥匙串 KEK + 两层信封 + SQLite 库 + `init/add/get/ls` | 重启进程取回一致;AAD 改 1 bit 必解不开;`strings vault.db` 搜不到明文;目录 0700、文件 0600 |
| M1 | `kind=ssh_key`:解析校验 + 导出 + `ssh-add --apple-use-keychain` | `keyland verify ssh` 三方指纹一致;导出权限精确 0600;对真 sshd `ssh -T` 成功 |
| M2 | Infisical 兼容只读面 + 常驻 agent(TCP+UDS) | 官方 CLI 0.45.19 `secrets-manager run/export(json/dotenv/yaml)`、`secrets get`、`projects get`、`environments get` 全部拿到库里的值 |
| M3 | 自研 OpenSSH agent(`ssh.sock`,ed25519) | 容器里真 sshd(`PasswordAuthentication no`)认证成功;`~/.ssh` 无私钥落盘;每次签名一行审计;带口令的 key 锁/解锁行为正确 |
| | 发布前修的 CLI 毛病 | `status` 不再顺手建库；`url --print-env` 真的能被 `eval`；`--expires` 按本机时区算；兼容层认 `slug/<slug>` 寻址 |
| M4-1 | `.klb` 备份容器 + `keyland backup` / `restore`（口令 PBKDF2-HMAC-SHA512 60 万轮或本机 KEK） | 23 例单测：AAD 整块绑住 `kdf`/`rounds`/`salt`（改一个 bit 就解不开，不会静默降级）、错口令与格式坏是两句不同的话、1 MiB 的值往返、prune 只删最旧的且不动别的文件；端到端真跑：口令备份 → 空库恢复后值一致（含私钥字节全等）、冲突不覆盖本地值、`--replace` 没 `--yes` 就退出码 2、pre-restore 真解得开、`--from-kek` 换目录解不开、`.klb` 与 `vault.db` 里搜不到明文与口令 |
| M4-2 | 恢复口令托管：备份口令进钥匙串 `com.keyland.recovery`（按数据目录分区），`restore` 取值顺序=显式输入 > 托管条目 > 交互问，用了托管的会打印一句；`keyland recovery [ls|show NAME|rm NAME]` 查看与删除；`--no-keychain` 不托管、`--icloud-sync` 交给 iCloud 钥匙串同步 | 7 例单测（同名条目覆盖不攒账、装机 tag 只认 8 位十六进制、文件 0600、显式口令不被托管条目抢走、托管回来的口令真能解开当时那份容器）；端到端真跑：托管后 `restore --dry-run` 不再问口令、错口令优先用调用方给的、`--no-keychain` 明说没记、`rm` 之后回落到交互问 |
| M4-3 | 菜单栏 UI：`NSStatusItem` 列表 / 搜索 / 复制 / 到期，`keyland ui run`；`ui dump` 是没有 GUI 时看的同一份 view-model；`ui smoke` 把"弹菜单、填搜索框、点一行"脚本化 | 实跑：`ui dump --query GH` 只剩匹配行且计数变成 2/5；`ui smoke --open` 报"搜索框拿到键盘：true"（这条真抓到 bug：菜单的模态事件跟踪里 GCD 主队列不泵，原先那次聚焦从来没生效过）；`--click GITHUB_TOKEN` 之后 `pbpaste` 就是值、`audit` 里 `actor=menu`；`--copy-ttl 2` 到点剪贴板被清空、`--copy-ttl 0` 留着不动（且只在内容仍是自己时清，判 `changeCount`）；复制时附 `org.nspasteboard.ConcealedType` |
| M4-4 | 定期 job（`Jobs.swift`）：一张 `job` 表 + 常驻进程里 30 秒 tick（`serve` / `ui run`，`--tick` 可调），受影响行数当锁；`expiry-scan` 6 小时一轮（还剩 7 天 / 1 天 / 已过期 三档各提醒一次，去重键带着 `expires_at` 所以续期会重新提醒），`backup-prune` 一周一轮（本地 14、云端 7）；`keyland jobs ls \| run [--now TS]` | 9 例单测：排期幂等（重启不把下次时间拨回当下）、同一行不被抢两次、跑完 `run_at` 推到 `+6 h`/`+7 d` 且回到 pending、三档边界（正好 7 天算进窗口、正好 1 天报 1 天那档）、发过不刷屏、续期之后重新提醒、不认识的类型失败但不卡死；端到端真跑：`jobs run` 打出两条提醒（`OLD_API_KEY 已经过期`、`MEET_JWT 还剩 1 天`）后再跑就是"没有到点的 job"；`serve --tick 2` 起 6 秒内两类 job 各跑一次、`kill -TERM` 干净收摊 |
| M5-1 | token 形状表（`Tokens.swift`）：4 类本地可生成（`hex32`/`github-webhook`/`base64url32`/`base62-40`，熵来自 `SecRandomCopyBytes` + 拒绝采样）+ 6 类只校验（GitHub PAT 两种、AWS key id/secret、Stripe、JWT）；`gen ls`/`gen TYPE`、`add --format`（有值校验、无值现造）、`rotate`、`history`、`expires`；形状认出来顺手填提示字段 | 9 例单测：本地种类自己造的值必过自己的校验且两次不同、provider 那 6 类一律 `RotationError`（话里点明谁能签发）、截断一位就说"截断"、经典/fine-grained 与 AKIA/ASIA 互相指对、JWT 缺段/缺 `alg`/空签名/非 base64url 各报各的、40 位 hex 认成 webhook 而非 base62、提示字段只留头 8 尾 4；`setExpiry` 单测钉"改日期不产生新版本、不往 `item_history` 塞重复密文"；端到端真跑：`add --format base62-40` 造值不打屏、`rotate` 后 v1 进历史、`gen github-pat` 退出码 2、截断粘贴被拒（`--force` 才放行）、`expires` 设/清都不涨版本 |
| M5-2 | MCP 服务（`keyland mcp`，stdio 上一行一条 JSON-RPC）+ 给只有 shell 的 agent 的 skill（`skills/keyland/SKILL.md`）：14 个工具；现行 2026-07-28 那代协议（版本随请求 `_meta` 走、`server/discover` 发现），`initialize` 那一代的老客户端照接；明文出口 `item_get` 默认关（要 `--allow-reveal`），写入类工具收了值也不回显；审计写 `mcp:<客户端名>`；`mcp --print-config` 出客户端配置（绝对路径 + `KEYLAND_HOME`） | 21 例单测：通知一律不回话、`_meta` 里认不了的版本回 `-32022` 并列出认的版本、老握手原样回显版本、`tools/list` 带 `cacheScope=private`、"没有这个工具"是 `-32602` 而工具失败是 `isError`、`item_list`/`audit_tail`/`token_generate` 的响应里搜不到明文、`item_get` 默认拒绝且不写 `reveal` 审计、开了开关审计是 `mcp:claude`、非 UTF-8 值走 base64、形状不对要 `force`、缺参数点名缺哪个；端到端真跑：真进程 stdin→stdout 六问六答（通知那轮不出声）、日志只在 stderr、`--allow-reveal` 开与关的取文明文对照、`--print-config` 的 command 是绝对路径且带上 env |
| M6-1 | 打包：`Scripts/build-app.sh` 拼 `dist/Keyland.app`（`com.keyland.app` + `LSUIElement` + 现画的 `AppIcon.icns` + ad-hoc 签名 + `lsregister`）；bundle 里零参数就是 `ui run`；`keyland ui notify [--send]` 自查通知链路；菜单页脚下面一行通知检测（允许 / 被关 / 没问过 / 没打包），发不出去时 `agent.log` 留「本来要发：…」 | 实测：零参数起 bundle ⇒ 监听 + 菜单栏 + job 都活、提醒走的是通知中心而不是打印；SIGTERM 干净收尾；`ui notify` 终端那份拒绝、bundle 那份报出 bundle id 与授权状态；`ui smoke --print-menu` 里打出 `通知：允许（横幅｜声音 开）`；`codesign --verify --strict` 通过 |

## 在做：M4 剩下的边角

菜单栏、定期 job、认证失败进审计、`agent.log` 轮转、打包（M6-1）都落地了，剩下的都是"要身份才能做"和插件：

1. Developer ID 签名 + 公证（脚本留了 `--identity`，之后加 `xcrun notarytool submit` 与 stapling），月底的 Apple Developer 到位就动。**发版链路已经通了**：打 tag → `release.yml` 核对 `AgentRouter.version` → 测试 → 打包 → `tar.gz` / `app.zip` / `SHA256SUMS` 发到 Release（`v0.1.0` 起）。差的正是签名这半：产物是 ad-hoc，别人下载要自己解隔离属性，所以"别人也能装"还不算说完。
2. 通知那一下授权只能人点：第一次跑弹的框点了不允许（或未注册被系统代拒）之后，得去 系统设置 › 通知 › keyland 打开 —— 没有命令行开关。

## 然后:M5 —— token 特性

生成器与轮换已经在 M5-1 落地：本地能造的四类（`hex32`/`github-webhook`/`base64url32`/`base62-40`）；GitHub PAT 两种、AWS、Stripe、JWT 只做形状校验与提示 —— 那几种本地拼出来的形状对但没人认,悄悄生成比不做好。**插件钩子（M5-2）也落地了**（[plugins.md](plugins.md)）：`install` / `health` 两个钩子、没装插件时默认步骤说去哪儿 + 要人贴、`keyland set` 收下半场、健康检查搭到期扫描的车走通知、明文只在 `--with-value` 时递出去。**多设备同步（M5-3）也落地了**（`keyland sync push/pull/status`）：以备份为单位、冲突本地赢、push 手动跑，模型见 [backup.md](backup.md)。**更新监测（M5-4）也落地了**（`keyland update check` + 每天一次的 `update-check` job，有新版走通知与菜单行）。剩下的：

- 明文值在 UI 里的复制/遮罩策略。

## 明确不做

多用户 / RBAC / 组织、35 种云集成、PAM、PKI 与动态密钥、folders、服务端多实例协调(队列、分布式锁)、Webhook、E2EE 客户端加密(我们的模型就是"你自己机器上的服务端加密")、Linux/Windows、把官方 `infisical agent` 指到本机(地址硬编码,做不到)、SSH 私钥进 Apple 的 iCloud 钥匙串(自有 access group)—— 2026-12-13 定：导出到 iCloud + 加密库进 iCloud + 口令进钥匙串已经覆盖需求，不追 Apple 那条通道(它本来就对第三方关闭，见 [ssh-agent.md](ssh-agent.md))。

| 事项 | 为什么值得 |
|---|---|
| RSA / ECDSA 的 agent 签名 | 现在只签 ed25519;要手写 `ssh-rsa` blob 与 DER↔raw,必须配 `ssh-keygen` 交叉验证 |
| `keyland run -- NAME=… -- cmd` | 比 `keyland get > 环境变量` 少一次明文落地 |
| `keyland import ssh-dir` / `import infisical` | 首次迁移最烦的就是这一步 |
| 兼容层错误码语义 | 项目不存在时我们回 `SecretPathNotFound`,严格说码不对(CLI 不看这个字段,但别的客户端看) |
| `--pub` 支持 stdin | 现在得先 `ssh-keygen -y -f k > x.pub` 落个文件 |
| 明文缓冲的强保证 | 现在清零是尽力;要做强保证得换自定义缓冲区 |
| Secure Enclave / 硬件绑定 KEK | 换机就解不开是现在的代价,值不值得换要看备份做完之后的体验 |
| 沙盒 + entitlements、Developer ID + 公证、brew formula | 发布三件套,需要先有签名身份 |
| iOS 轻客户端（列表 + 复制到剪贴板 → moshi/Shellfish 那类应用导入） | 在考虑（2026-12-13 定调）：交互锁死在"列表 + 复制"，不做重机制 |
