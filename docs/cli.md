# CLI 参考

`keyland help` 打的就是这张表；这里补每个命令的行为。真跑的输出示例在 [getting-started](getting-started.md)。

## 全局约定

- **stdout 是数据，stderr 是话**：`keyland get X > f` 拿到的一定是原样字节。
- 出错退出码 `2`，消息前缀 `keyland: ` 走 stderr。
- `--project SLUG` 缺省 `default`，`--env ENV` 缺省 `dev`（环境名 1–32 位小写字母/数字/`_`/`-`）。
- 数据目录默认 `~/Library/Application Support/keyland`，`KEYLAND_HOME` 换（换目录 = 换一把 KEK）。
- 值一律不进命令行参数（`ps` 看得见）：`--stdin` / `--value-from-file` / `--value-from-env`。

## 建库与状态

| 命令 | 行为 |
|---|---|
| `keyland init` | 建目录(0700)与库、KEK 进钥匙串、铸 HTTP bearer、建 `default` 项目；幂等 |
| `keyland status` | 数据目录 / KEK 来源 / install id / 条目数 / agent 与 `ssh.sock` 在不在 / 能签的身份 |
| `keyland version` | `keyland 0.3.9 (schema 1)` |

## 项目

`keyland project add work --name 工作` / `project ls`。项目是命名空间不是安全边界（同一把 KEK 加解密所有项目）。

## 存与换值

```
keyland add NAME (--stdin | --value-from-file P | --value-from-env V | --format 本地能造的种类)
              [--project S] [--env E] [--kind token|ssh_key|secret]
              [--hint T] [--expires YYYY-MM-DD] [--strip-trailing-newline] [--force]
keyland set NAME (--stdin | --value-from-env V | --value-from-file P) [--format T] [--hint T] [--force]
```

- `add` 拒绝重名（故意的）；换值走 `set`：旧值进 `item_history`，提示字段跟着换。
- `--format` 两用：值从外面来 → **校验形状**（粘贴截断当场报，`--force` 放行）；没给值且本地能造 → **现造一条**（不进 argv、不打屏）。
- `--kind ssh_key` 解析私钥自动填指纹（带口令的推不出，只警告）。
- `--kind ssh_key` **不给值**就现造一把 ed25519 存进去（`--comment C` 写进 key 注释，缺省 `keyland NAME`）；菜单的「新建 SSH 密钥…」走的就是这条路。
- `--expires` 按本机时区零点算；到期只提醒，不自动禁用/删除。

## 看、取、删

```
keyland ls [--project S] [--env E] [--kind K]      # 不解密：kind/项目/环境/名字/指纹/字节数/到期
keyland get NAME [--project S] [--env E] [--out P]  # 原样字节；--out 落 0600 文件
keyland rm NAME [--project S] [--kind K]
```

## token：生成与轮换

```
keyland gen ls / gen TYPE [--count N]     # N≤20
keyland rotate NAME [--format TYPE]       # 现造一条盖上，旧值进 item_history
keyland history NAME                      # 换下来过哪些版本（不给值）
keyland expires NAME --expires D | --clear   # 只改到期，不产生新版本
```

| 谁能造 | 种类 | `gen` / `rotate` |
|---|---|---|
| 本地 | `hex32`、`github-webhook`、`base64url32`、`base62-40` | 生成 |
| 对方 | `github-pat`、`github-fine`、`aws-key-id`、`aws-secret`、`stripe-key`、`jwt` | **拒绝**，只校验形状 |

本地拼的 `ghp_…` 形状对但没人认 —— 悄悄生成比不做好，所以 provider 那类会说去哪儿签：

```
$ keyland gen github-pat
keyland: GitHub 经典 PAT（`ghp_` + 36 位） 只有 GitHub 能签发：本地重新生成只会造出一条形状对、但没人认的废品。去 GitHub 那边重新签发，再存回这一条
```

校验挡的是粘贴截断这种真事故：

```
$ printf 'ghp_…34位…' | keyland add CUT --stdin --format github-pat
keyland: GitHub 经典 PAT（`ghp_` + 36 位） 形状对不上：ghp_ 后面是 34 位，应该是 36 位（少的那截基本就是粘贴被截断了）
```

提示字段永远是 `头8…尾4`（短于 13 位只打头 4 位），那不是密文。

## SSH 私钥

```
keyland export ssh --name N [--icloud] [--dest PATH|目录] [--force] [--ssh-add|--ssh-add-plain]
keyland export public --name N [--comment C]   # 公钥行（ssh-ed25519 …）到 stdout
keyland install ssh --name N --target user@host [--port P] [--comment C] [--dry-run]
keyland verify ssh --name N --pub PATH
```

- `export ssh`：私钥 `0600` 落盘（已存在拒绝，`--force` 覆盖）+ 跟一份 `<dest>.pub`（`0644`）；`--dest` 给目录就写 `<目录>/<名>`。
- `--icloud`：只把**公钥**写进 iCloud Drive 的 `keyland/ssh/`；私钥不进任何同步盘（去别的机器走 `sync push`，送手机/别的应用走 ssh 行子菜单的「分享私钥文件」—— 0600 临时副本进分享面板，AirDrop 给 moshi/Shellfish 这类客户端导入）。
- `install ssh --target`：公钥装进目标机 `~/.ssh/authorized_keys`（整行去重，装过不重复写）。私钥不出本机，认证提示照常出现在终端。`--dry-run` 只打将跑的命令。
- `verify ssh`：对三方指纹（库里记的 / 库里字节推的 / `--pub` 文件的）。`--pub` 只收文件路径。
- `export public`：公钥行到 stdout（创建完要拿公钥、给别的机器或网页上贴）。老式 PEM 推不出就报错。
- 造的时候能选类型：`add --kind ssh_key --type ed25519|ecdsa-p256|rsa-2048|rsa-3072|rsa-4096`（缺省 ed25519）。注意 keyland 的 ssh agent 只签 ed25519 —— 别的类型走 `~/.ssh` 文件用。
- **装进 `~/.ssh`**：网页「装进 ~/.ssh」或菜单造 key 弹窗的「写进 ~/.ssh」（`~/.ssh/<名>` 0600 + `.pub` 0644，重名拒绝）；CLI 就是 `export ssh --dest ~/.ssh`。

## 常驻 agent

```
keyland serve [--port N] [--tick 30] [--log-file PATH]   # 前台；Ctrl-C 停
keyland agent install | uninstall | status               # 开机自启（显式跑，不自动装）
keyland url [--print-env]        # HTTP 地址；--print-env 打 export 行给 eval
keyland ssh-sock [--print-env]   # ssh.sock；--print-env 打 export SSH_AUTH_SOCK=…
keyland token [--rotate]         # HTTP bearer（--rotate 换新，旧的立刻失效）
keyland unlock NAME [--ttl 秒] (--passphrase-from-env V | --passphrase-from-file P | --stdin)
keyland lock NAME
```

`serve` 一个进程开三条面，同一数据目录靠 `flock(agent.lock)` 只许一个：

| 面 | 端点 | 认证 |
|---|---|---|
| TCP | `127.0.0.1:<port>`（缺省内核挑，写进 `port` 文件） | bearer，恒定时间比较 |
| UDS | `agent.sock` | 免 bearer（文件权限 + 对端 uid 校验） |
| UDS | `ssh.sock` | OpenSSH agent 协议 |

- `--print-env` 只打 `export` 行（agent 没在跑就什么都不打，错误走 stderr）—— 为的是 `eval "$(…)"` 不被提示语打成语法错误。
- bearer 是 JWT 形状但签名段是随机数：整串就是凭据，claims 不可当输入。
- `unlock`/`lock` 管带口令私钥的签名材料进出内存（[ssh-agent.md](ssh-agent.md)）。

## 备份与恢复

```
keyland backup [--out P] [--force] [--cloud] [--keep 14] [--cloud-keep 7]
               [--recovery NAME] [--no-keychain | --icloud-sync]
               [--from-kek | --gen-passphrase | --passphrase-from-file P | --stdin]
keyland restore FILE [--merge | --replace] [--dry-run] [--yes] [--recovery NAME]
               [--passphrase-from-file P | --stdin]
keyland recovery [ls | show NAME | rm NAME]
```

| | 行为 |
|---|---|
| `backup` | 整库 → `.klb`（PBKDF2-HMAC-SHA512 60 万轮）。口令 <20 字符 / 带换行直接拒，没有绕过开关 |
| `--from-kek` | 本机 KEK 派生，不要口令 —— **换机器解不开**，只当同机安全网 |
| `--gen-passphrase` | 现造强口令，**只打印一次** |
| `--cloud` | 默认那份拷 iCloud Drive `keyland/`；没 iCloud 只提示，不算失败 |
| `--keep/--cloud-keep` | 只清 `.klb`、从最旧删；下限都是 1 |
| `restore FILE` | **两遍**：先全量校验（结构/名字/类型/base64/`ssh_key` 指纹），一条不过就中止，库里不动 |
| `--dry-run` | 只报数字 |
| `--merge`（默认） | 同值跳过、不同值记冲突且**本地赢**（绝不覆盖） |
| `--replace --yes` | 清空重建；动手前自动留 `pre-restore-*.klb` |
| 口令来源 | 显式输入 > 本机托管 > 交互问；用了托管会先说明，不悄悄用 |
| `recovery` | 托管口令的 ls / show / rm（列表不含口令） |

口令永不进 argv、永不进审计（审计只有条数、密钥来源、文件名）。托管与"忘了会怎样"：[backup.md](backup.md)。

## 同步

以备份为单位（.klb），不搬 SQLite —— 模型见 [backup.md](backup.md)。

```
keyland sync status
keyland sync push [--gen-passphrase|--from-kek|--stdin] [--recovery N] [--icloud-sync] [--no-keychain]
keyland sync pull [--file P] [--dry-run] [--from-kek|--recovery N|--stdin]
```

- `push`：出快照 + 拷 iCloud Drive `keyland/`（`--from-kek` 换机器解不开，跨机器要用口令派生）。手动跑。
- `pull`：云端最新那份 merge（新条目写入、同值跳过、冲突本地赢）；要以对方为准走 `restore --replace`。
- `status`：两边各几份、上次 push/pull。

## 审计

`keyland audit [--limit N]`（默认 50）。`actor`：`cli:uid<N>` / `http:uds` / `http:tcp` / `ssh-agent` / `menu` / `plugin:health` / `mcp:<名>`。`DETAIL` 只有指纹、长度、文件名 —— 永远没有明文。

## 菜单栏

```
keyland ui run [--copy-ttl 15] [--port N] [--tick 30]    # 菜单栏 + 就地起 agent
keyland ui dump [--json] [--query Q] [--now TS] [--ssh]  # 菜单的 view-model，无 GUI 也能看
keyland ui smoke [--open] [--query Q] [--click NAME] [--print-menu] [--stay N]
keyland ui notify [--send]                               # 通知为什么没来（要在 .app 里那份问）
keyland ui page                               # 浏览器开管理页（URL 带 #token）
```

- token 行点一下 = 复制值；**ssh 行是二级菜单**：复制公钥 / 分享…（**对外 = 公钥**）/ 装进 `~/.ssh` / 公钥进 iCloud / 送到我的设备（AirDrop 私钥，给 moshi/Shellfish 导入）/ 复制私钥（慎）/ 在管理页打开（定位高亮）/ 删除。复制反馈走**系统通知**（图标不动、托盘不塞提示）；剪贴板带 `ConcealedType`，默认 15 秒后清。
- 菜单里一行**通知检测**（允许 / 被关 / 没问过 / 没打包）：授权只有第一次弹框，错过就一直静默。
- `ui dump` 全程不解密；`ui smoke` 是渲染层的验收口（截图这条路不可靠：没屏幕录制授权的 `screencapture` 只给一张全黑图）。
- 菜单里有「新建 SSH 密钥…」（问名字 → 造 ed25519 → 指纹入库，公钥可复制）和「管理页面…」（浏览器）；有新版那行是「更新并重启到 …」，点了就地装。

## 开关与更新

```
keyland config                                # 看三个开关
keyland config menu-bar|cloud|update-auto on|off
keyland update [--check] [--app PATH]         # 问 GitHub 有没有新版；不给 --check 就查完就装
```

- **自动更新**（`update-auto`，缺省开）：`update-check` 每天查，有新版就下 zip → 对发布里 `SHA256SUMS` 的 SHA-256 → 原子换包（旧包挪 `.old-*` 兜回滚）→ 重启。关了就只通知，手动 `keyland update`。跑在 `.app` 里那份才有包可换；裸二进制用 `--app /Applications/Keyland.app` 指一个。
- **管理页**（`/manage`，浏览器，主界面）：列表 + 过滤、建 SSH 密钥（可选类型/过期，当场给公钥行，可一键装进 `~/.ssh`）、建 token（**生成方案下拉 + 过期时间**，值只在创建那一次出现，直接进剪贴板 —— 剪贴板失败有兜底：始终显示出来手选）、装进 `~/.ssh`、删条目。项目/环境收进"位置"折叠（默认 `default/dev`）。写接口 `POST /api/v1/ssh-keys`、`POST /api/v1/ssh-keys/install`、`POST /api/v1/tokens`、`POST /api/v1/ssh-keys/public`、`DELETE /api/v1/keys`、`GET /api/v1/formats`（生成方案列表），全卡 bearer；存量条目的**值**不走 HTTP（复制值还是菜单 / `keyland get`）。
- **生成方案走插件**：内置只留常见几种（`hex32` / `base64url32` / `base62-40` / `github-webhook` 等，`keyland gen ls` 看全）；插件声明 `generate` 钩子（脚本回 `{"value":"…"}`）+ `formats` 就出现在下拉里，自定义方案不改代码。内置同名的优先（插件管自己的方案）。

## 定期 job

`keyland jobs ls [--now TS]` / `jobs run [--now TS]`。没有队列就一张 `job` 表；`serve`/`ui run` 每 30 秒扫一次（`--tick` 可调），谁把 `pending` 改 `running` 谁跑：

| kind | 每隔 | 干什么 |
|---|---|---|
| `expiry-scan` | 6 小时 | 7 天 / 1 天 / 已过期 三档各提醒一次（`meta` 去重，改到期时间会重新提醒）；顺带跑插件的 `health` 钩子 |
| `backup-prune` | 一周 | `.klb` 按保留数剪（本地 14、云端 7）。不自动备份 —— 备份要口令 |
| `update-check` | 一天 | 问 GitHub 有没有新版，有就通知一次（[开关与更新](#开关与更新)） |

通知内容只有名字与相对时间（通知中心里别的 app 也看得见）。真通知要 `.app`；终端里跑就把该发的打印出来。

## 开关与更新

```
keyland config                     看
keyland config menu-bar on|off     .app 要不要菜单栏图标（关了只跑 agent）
keyland config cloud on|off        允不允许往 iCloud 放（sync/backup --cloud/--icloud 都听它）
keyland update check               问 GitHub 有没有新版（只读公开 releases）
keyland link [PATH] [--force]      软链到 PATH（默认 ~/.local/bin/keyland）
```

两个开关存库 meta（缺省开）；`update-check` job 每天查一次，有新版才通知、菜单多一行。稳定版用户不追 beta。

## 插件

外部脚本挂进来，写法见 [plugins.md](plugins.md)：

```
keyland plugin ls / check [NAME]
keyland plugin steps [NAME] [--format T] [--reason R] [--with-value]
keyland plugin health [--name N] [--notify] [--with-value]
keyland plugin call NAME HOOK [--name N] [--with-value]
```

明文默认不递给插件（`needs_value` + `--with-value` 才递；自动路径永远不递）。`rotate` 撞到 provider 种类时走的就是 `plugin steps`。

## 给模型用（MCP）

```
keyland mcp [--allow-reveal]
keyland mcp --print-config
```

14 个工具默认没有明文出口；`item_get` 要 `--allow-reveal` 才开。协议 2026-07-28，老客户端照接。细节：[mcp.md](mcp.md)。

## 还没实现的命令

`keyland run`（往子进程注入 env）、`keyland import …`。计划见 [roadmap.md](roadmap.md)。
