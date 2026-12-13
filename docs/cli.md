# CLI 参考

`keyland help` 打的就是这张表(内容一致,这里补每个命令的实际行为)。

## 全局约定

- **stdout 是数据,stderr 是话**。`keyland get X > f` 拿到的是原样字节,提示语不会混进去。
- 出错时退出码 `2`,消息前缀 `keyland: `,走 stderr。`0` 是成功;`keyland status` 在没建库时也给非 0(它现在是只读的,不会顺手建库)。
- `--project SLUG` 缺省 `default`;`--env ENV` 缺省 `dev`。环境名限 1–32 位小写字母/数字/`_`/`-`。
- 数据目录默认 `~/Library/Application Support/keyland`,`KEYLAND_HOME` 可换(相对路径按当前目录展开)。钥匙串账号带数据目录的**规范路径**,所以换目录等于换一把主密钥。
- `KEYLAND_INSECURE_KEK_FILE=PATH` 把 KEK 存成 `0600` 文件 —— 给测试和没有签名身份的开发机用,每次调用都会打一行警告,不是产品模式。

## 建库与看状态

| 命令 | 行为 |
|---|---|
| `keyland init` | 建目录(0700)与库、铸 KEK 存钥匙串、铸 HTTP bearer、建 `default` 项目。幂等:再跑一次不会覆盖已有 KEK |
| `keyland status` | 数据目录、KEK 来源、install id、条目数(按 kind/环境)、agent 是否在跑、`ssh.sock` 在不在听、能签的身份表 |
| `keyland version` | `keyland 0.2.0-beta.2 (schema 1)`,`schema` 是 SQLite 的 `user_version` |

## 项目

```
keyland project add work --name 工作     # work	工作	5b2954fa-…
keyland project ls
```

项目是命名空间,不是安全边界——同一把 KEK 加解密所有项目。

## 存

```
keyland add NAME (--stdin | --value-from-file PATH | --value-from-env VAR | --format 本地可造的种类)
              [--project SLUG] [--env ENV] [--kind token|ssh_key|secret]
              [--hint TEXT] [--expires YYYY-MM-DD] [--strip-trailing-newline] [--force]
```

- 值必须非空(要存空值目前直接拒绝,避免误存)。
- 同名同环境同 kind 已存在 ⇒ 报错,不覆盖;换值走 `keyland rotate`(留历史)或 `rm` + `add`。
- `--format` 有两种用法:值从外头来时**校验形状**(粘贴截断当场就报,`--force` 才放行);一个值来源都没给、而该种类本地能造时**现造一条**存进去(值不进 argv、不打屏,`ps` 与终端回滚里都没有)。见下面 [token：种类、生成与轮换](#token种类生成与轮换)。
- 没给 `--format` 时形状表会**认**一下这条像哪种,认出来就顺手填提示字段(并且说明是认出来的)。
- `--kind ssh_key` 会解析私钥并自动填指纹,解析不出公钥只警告不拒绝:
  ```
  私钥：ssh-ed25519 openssh SHA256:lYQy…
  已存 work/dev/ssh_key/id_work v1（399 B）
  ```
- `--expires` 按本机时区零点计,`ls` 里显示成 `exp 2027-03-01 00:00:00`;过期条目 `ls` 标 `EXPIRED`。到期会提醒(见下面[定期 job](#定期-job)),但**不会自动禁用或删条目** —— 那件事没做,提醒只是通知。
- `--strip-trailing-newline`:去掉值结尾的换行(从文件读来的 token 常带)。

### 换值：set

```
keyland set NAME (--stdin | --value-from-env VAR | --value-from-file PATH)
              [--format TYPE] [--hint TEXT] [--force]
```

- 把新值盖到已有条目上。`add` 拒绝重名是故意的（别把新条目写到旧名字上），换值走这条。
- 旧值进 `item_history`（也是密文，`keyland history` 看版本）；提示字段跟着换：`--hint` 说了算，没给但认得出种类就按它的规矩来（头尾几位）。
- `--format` 校验形状（`--force` 放行）。
- 这条是插件流程的下半场：[插件](plugins.md) 的 `install` 步骤说"去对方那儿签一条、贴回来"，贴回来走它。

## 看与取

```
keyland ls [--project SLUG] [--env ENV] [--kind K]   # 不解密,只有 kind/项目/环境/名字/指纹/字节数/到期
keyland get NAME [--project SLUG] [--env ENV] [--out PATH]
```

`get` 输出原样字节,`--out` 落文件(0600)。两者都写审计。

`keyland rm NAME [--project SLUG] [--kind K]` 删除条目(历史一起删,当前没做保留)。

## token：种类、生成与轮换

```
keyland gen ls                        # 有哪些种类、谁能造、干什么用
keyland gen TYPE [--count N]          # 现造一条打到 stdout（N 最多 20）
keyland rotate NAME [--format TYPE]   # 现造一条新的盖上，旧值进 item_history
keyland history NAME [--env ENV]      # 被换下来过哪些版本（版本/时间/原因，值不外泄）
keyland expires NAME --expires YYYY-MM-DD | --clear
```

种类分两类,这条线是**故意**划的:

| 谁能造 | 种类 | `gen` / `rotate` |
|---|---|---|
| 本地 | `hex32`、`github-webhook`、`base64url32`、`base62-40` | 生成;熵来自 `SecRandomCopyBytes`,取字母表下标用拒绝采样(不留取模偏差) |
| 对方 | `github-pat`、`github-fine`、`aws-key-id`、`aws-secret`、`stripe-key`、`jwt` | 拒绝,只校验形状与填提示字段 |

本地随机拼一条 `ghp_…`,形状跟 GitHub 真发的那条一模一样、GitHub 却不认。工具要是悄悄把它存进库、再报一句"轮换完成",用户就带着一条废品去 GitHub 了 —— 那比不做还糟。所以 provider 那一类**不做生成**,`gen`/`rotate` 会说明去哪儿要新的:

```
$ keyland gen github-pat
keyland: GitHub 经典 PAT（`ghp_` + 36 位） 只有 GitHub 能签发：本地重新生成只会造出一条形状对、但没人认的废品。去 GitHub 那边重新签发，再存回这一条
```

校验器管的是天天发生的真事故:**粘贴截断**。存进去时少四个字符,三个月后排查最值钱:

```
$ printf 'ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ01234567' | keyland add CUT --stdin --format github-pat
keyland: GitHub 经典 PAT（`ghp_` + 36 位） 形状对不上：ghp_ 后面是 34 位，应该是 36 位（少的那截基本就是粘贴被截断了）
  确认这条就是要存的那条，就加 --force
```

形状相近的会认串,所以在话里就把该用哪个种类说出来:经典 PAT 存成 fine-grained 会提示 `改用 --format github-fine`,`ASIA` 开头会说明"那是 STS 临时凭据,几小时就废"。

`rotate` 只动本地能造的那几类,认不出这条现在是哪种就停下让你 `--format` 指明白(不猜):

```
$ keyland rotate OWN_KEY
OWN_KEY v1 → v2：新值按 base62-40 的形状盖上去了
  旧值还在 item_history 的第 1 版里（也是密文）：keyland history OWN_KEY
  用它的那边（自家服务的配置、webhook 设置…）也得换成新值 —— 旧值在那边并没失效

$ keyland history OWN_KEY
VERSION  什么时候             为什么
v1       2026-12-12 15:48:35  轮换（base62-40）
现在生效的是 v2；每条最多留 8 版旧值（库里 meta 的 retain_versions 可调，旧版都是密文）
```

旧值 CLI 取不出来(`get` 只解当前版本),要回滚就 `rm` 再 `add` 把旧值粘回去。`expires` 只改到期时间,**不产生新版本** —— 值没变,历史里多存一份一模一样的密文只会把真正该留的那版挤出保留窗口:

```
$ keyland expires OWN_KEY --expires 2027-01-31
OWN_KEY 的到期时间：2027-01-31 00:00:00
  到期提醒按新时间重来：还剩 7 天 / 1 天 / 已过期 各一次，旧那份去重记录挡不住它
```

提醒怎么发、什么时候发见下面[定期 job](#定期-job)。提示字段(`ls`、菜单、备份明文头里那个)永远是 `头8…尾4`、短于 13 位只打头 4 位 —— 那几个位置都不是密文。

## SSH 私钥

```
keyland export ssh --name NAME [--icloud] [--dest PATH|目录] [--force] [--ssh-add|--ssh-add-plain]
keyland install ssh --name NAME --target user@host [--port N] [--comment C] [--dry-run]
keyland verify ssh --name NAME --pub PATH
```

- `export ssh` 用 `O_CREAT|O_EXCL` + `fchmod`，权限精确 `0600`；目标已存在就拒绝，除非 `--force`。审计记 `dest=./out_id bytes=399`。`--dest` 给目录就写进 `<目录>/<条目名>`；公钥跟着写一份 `<dest>.pub`（`0644` —— 进程 umask 是 0077，得显式补这下）。
- `--ssh-add` 之后走 `ssh-add --apple-use-keychain`（让 Apple 的钥匙串记口令），`--ssh-add-plain` 只 `ssh-add`。
- `install ssh --target user@host` 把公钥**直接装到目标主机**的 `~/.ssh/authorized_keys`（ssh-copy-id 干的事）：整行 `grep -qxF` 去重，装过就说"已装过"不重复写；远端只跑一段固定 shell（公钥行整条单引号包住，comment 里的引号按 shell 规矩拆开 —— 不转义就是注入）。**私钥不出本机**：连接走这台机器的 ssh（agent 就是 keyland），密码/2FA 提示原样出现在终端。`--dry-run` 只打公钥与将要跑的命令。
- `--icloud` 只把**公钥**写进 iCloud Drive 的 `keyland/ssh/`（0644，公开材料随便放）；**私钥不进任何同步盘** —— 要到别的机器走 `keyland sync push`（加密容器），要装进别的应用走菜单栏的 ⌥-「分享…」（私钥要两步确认，只分享导出的文件）。Apple 自家的 iCloud 钥匙串 SSH 通道第三方进不去（`com.apple.ssh.passphrases` 只给 Apple 签名的 `ssh` 存口令）；keyland 走自己的 access group 那条路要 provisioning profile 签名，签名到位就做（[roadmap](roadmap.md)）。
- `verify ssh` 要比对三方指纹:库里存的 hint、从库里字节推的、`--pub` 文件里的。`--pub` 得是**文件路径**(`ssh-keygen -y -f 私钥 > x.pub` 的产物),不支持 stdin。

## 常驻 agent

```
keyland serve [--port N] [--tick 30]  # 前台;Ctrl-C 停。--tick 是定期 job 扫表的秒数
keyland agent install | uninstall | status
keyland url [--print-env]
keyland ssh-sock [--print-env]
keyland token [--rotate]
keyland unlock NAME [--project SLUG] [--env ENV] [--ttl 秒] (--passphrase-from-env V | --passphrase-from-file P | --stdin | 交互输入)
keyland lock NAME [--project SLUG] [--env ENV]
```

`serve` 同时开三条面,同一数据目录靠 `flock(agent.lock)` 全局只允许一个:

| 面 | 端点 | 认证 |
|---|---|---|
| TCP | `127.0.0.1:<port>`(`--port` 缺省让内核挑),实际端口写 `port` 文件(0600) | 必须带 bearer,恒定时间比较;UDS 专属端点在这条面上直接 404(连"存在"都不承认) |
| UDS | `agent.sock`(0600,accept 后 `getpeereid` 校验 uid) | 免 bearer——文件权限即凭据 |
| UDS | `ssh.sock`(0600) | 免 bearer;说的是 OpenSSH agent 协议,不是 HTTP |

```
$ keyland url
http://127.0.0.1:59846

$ keyland url --print-env
export INFISICAL_URL_NO_UPDATE=http://127.0.0.1:59846/api
export INFISICAL_TOKEN=eyJhbGciOi…
```

`--print-env` 只打 `export` 行,给 `eval "$(keyland url --print-env)"` 用;agent 没在跑时它什么都不打,错误走 stderr(否则 eval 会被提示语打成语法错误)。`ssh-sock --print-env` 同理,打 `export SSH_AUTH_SOCK="…"`。

`token` 打 bearer;`--rotate` 换新的、老的立刻失效(正在跑的 agent 要重启才认)。bearer 是 JWT 形状但**签名段是随机数**——整串本身就是凭据,claims 不许当可信输入。

`agent install` 不藏在哪条命令背后偷偷装:必须显式跑。plist 里的程序路径是 realpath 后的绝对路径(launchd 的 cwd 是 `/`,相对路径永远起不来)。

`unlock` / `lock` 管的是"带口令的私钥的签名材料能不能进内存",细节见 [ssh-agent.md](ssh-agent.md)。

## 备份与恢复

```
keyland backup [--out PATH] [--force] [--cloud] [--keep 14] [--cloud-keep 7]
               [--recovery NAME] [--no-keychain | --icloud-sync]
               [--from-kek | --gen-passphrase | --passphrase-from-file P | --passphrase-from-env V | --stdin]
keyland restore FILE [--merge | --replace] [--dry-run] [--yes]
               [--recovery NAME]
               [--passphrase-from-file P | --passphrase-from-env V | --stdin]
keyland recovery [ls | show NAME | rm NAME]
```

| 参数 / 命令 | 行为 |
|---|---|
| `keyland backup` | 整库快照 → `.klb`，默认进 `<数据目录>/backups/`（文件 0600、目录 0700）。口令派生用 PBKDF2-HMAC-SHA512 60 万轮；少于 20 字符、首尾带空白、夹换行的口令直接拒，没有绕过开关 |
| `--out PATH` | 写到你给的路径，不参与 `backups/` 的排序与保留；文件已存在会拒绝（`O_EXCL`），`--force` 才覆盖 |
| `--cloud` | 把默认目录那份拷进 iCloud Drive 的 `keyland/`；没开 iCloud Drive 只是一句提示，不算失败 |
| `--keep 14` / `--cloud-keep 7` | 只清 `.klb`，从最旧的开始删；两个下限都是 1（`0` 会被拒，防止一把清空） |
| `--from-kek` | 用本机 KEK 派生密钥，不要口令。**换机器或换 `KEYLAND_HOME` 都解不开**，只当同机安全网 |
| `--gen-passphrase` | 生成一条去易混字符的口令并**只打印一次** |
| `--recovery NAME` | 托管这条备份的口令时用的条目名，默认取备份文件名（去掉 `.klb`） |
| `--no-keychain` | 口令**不**托管，本机哪儿都不留；输出会明说"口令没记在 keyland 里" |
| `--icloud-sync` | 托管的条目交给 iCloud 钥匙串同步（默认只留本机）。开了它换机器才可能自动拿到口令，端到端加密不变 |
| `keyland restore FILE` | 两遍：先把每条校验一遍（库结构版本、项目/环境名、类型、base64、`ssh_key` 还得能解析且与记录的指纹一致），全对才写库；一条不过就中止，库里一条都不动 |
| `--dry-run` | 只报数字；库不动，`backups/` 里也不多一份文件 |
| `--merge`（默认） | 同值记 `跳过`；不同值记进 `冲突` 并**保持库里原值**，绝不覆盖 |
| `--replace --yes` | 先删光库里所有条目再按备份重建；没有 `--yes` 就直接退出码 2 |
| 口令从哪儿来 | restore 按 **显式给的输入 > 本机托管的条目 > 交互问** 取。用了托管的那条会先打印一句"用了本机托管的口令：NAME"，不会悄悄用；你显式给了 `--stdin` / `--passphrase-from-*` 就以你给的为准 |
| `keyland recovery` | 列出本机托管的恢复口令（名字、对应备份文件、装机 tag、时间、`本机`/`iCloud`）；`show NAME` 把口令打到 stdout，`rm NAME` 删掉。列表不含口令 |

口令一律不进命令行参数（`ps` 里躺着的口令等于贴在备份文件旁边）。审计里对应 `backup` / `restore` / `recovery` 三个动作，`DETAIL` 只有条数、密钥来源（`key=stored:NAME` 这种）、文件名——**口令本身永不进审计**。托管在哪、能不能关掉、和"忘了口令"的关系：[backup.md](backup.md#口令放哪儿)。真跑过的完整输出、容器字节布局、什么情况下解不开：[backup.md](backup.md)。

## 同步

多设备同步：**以备份为单位（.klb），不搬 SQLite** —— 模型与原因见 [backup.md](backup.md) 的"多设备同步"一节。

```
keyland sync status
keyland sync push [--from-kek | --gen-passphrase | --passphrase-from-file P | --stdin]
                  [--recovery NAME] [--icloud-sync] [--no-keychain] [--keep N] [--cloud-keep N]
keyland sync pull [--file PATH] [--dry-run] [--from-kek | --recovery NAME | --passphrase-from-file P | --stdin]
```

- `push`：出一份快照（和 `backup` 同一容器、同一套口令规矩）+ 拷去 iCloud Drive 的 `keyland/`。**手动跑** —— 备份要口令，没人看着的定时器拿不到。跨机器必须口令派生（`--from-kek` 换机器解不开）；`--gen-passphrase` 现造强口令只打一次，`--icloud-sync` 顺手托管进 iCloud 钥匙串（端到端加密），另一台 `pull` 就不用抄口令。
- `pull`：云端最新那份 merge 进本地 —— 新条目写入、同名同值跳过、**值不同记冲突且本地赢**（不覆盖）。要以对方为准：`keyland restore 那份.klb --replace`（动手前自动留 pre-restore 快照）。`--dry-run` 只报不动。
- `status`：两边各几份、上次 push/pull 什么时候。这个账记在本机库里，不跟 .klb 走。
- 没开 iCloud Drive 的机器：`push` 只落本地；`pull --file` 拿 U 盘拷来的那份也行。

## 审计

```
keyland audit [--limit N]     # 默认 50
```

```
WHEN                 ACTOR       ACTION  PROJECT  ITEM     KIND     OK  DETAIL
2026-12-10 09:28:30  cli:uid501  verify  work     id_work  ssh_key  y   指纹一致 SHA256:lYQy…
```

`actor` 的取值:`cli:uid<N>`(短命令)、`http:uds` / `http:tcp`(agent 两条面)、`ssh-agent`(签名请求)、`menu`(菜单栏点的一行)。`DETAIL` 里只允许指纹、长度、dest,永远不写明文值。签名行(`agent_sign`)只有 `ssh` 真的请求签名时才出现,`ssh-add -l` 只列身份不签名。

## 菜单栏

```
keyland ui run [--copy-ttl 15] [--port N] [--tick 30]   # 菜单栏 + 就地起 agent（它就是 serve 的宿主）
keyland ui dump [--json] [--query Q] [--now TS] [--ssh] # 菜单里那份数据，不弹 GUI 也能看
keyland ui smoke [--open] [--query Q] [--click NAME] [--print-menu] [--stay N] [--copy-ttl S]
keyland ui notify [--send]                        通知为什么没来：有没有 bundle、系统认不认这个 bundle id、
                                                  授权到哪一步、横幅与声音怎么设的；--send 发一条真通知。
                                                  得用打包后的 app 里那份可执行文件问（终端里那个没 bundle id）
```

菜单页脚下面有一行**通知检测**（`通知：允许（横幅｜声音 开）` / `被关了` / `还没允许` / `不可用`）：授权只有第一次会弹框，错过就一直静默，所以这个状态必须看得见。`ui smoke --print-menu` 的 dump 里也带这一行（先等状态问回来再打，不是赌异步）。

`ui run` 是 serve 的图形宿主：一个进程里既有那三条监听（TCP / `agent.sock` / `ssh.sock`）也有 `NSStatusItem`。别指望"菜单栏连另一个 serve"——同一数据目录只有一个 agent（`flock` 在那儿等着）。图标没有 Dock 位、不进 ⌘Tab；点开是一个搜索框加按项目分组的列表，打字即过滤。

`ui dump` 打的就是菜单那份 view-model（全程不解密，只有字节数与指纹/前缀），所以列表、搜索、到期这三件事在没有屏幕的机器上也能验收：

```
$ keyland ui dump
条目 5/5　ssh 身份 0（不能签 0）　查询：无
将到期 / 已过期
  token OLD_API_KEY [dev] 1B · 已过期 559 天
  token MEET_JWT [dev] 1B · 还剩 1 天
default（default）· 3 条
  ssh_key GH_SSH [dev] 444B · SHA256:Tbacc/PuhD3ZSzJAKzicTyRjqyghzv9HP8uJo75isw4
  token GITHUB_TOKEN [dev] 15B · ghp_live…c123
  token OLD_API_KEY [dev] 1B · 已过期 559 天
工作（work）· 2 条
  token MEET_JWT [dev] 1B · 还剩 1 天
  token STAGING_DB_URL [staging] 1B · postgres://…:5432

$ keyland ui dump --query GH
条目 2/5　ssh 身份 0（不能签 0）　查询：GH
default（default）· 2 条
  ssh_key GH_SSH [dev] 444B · SHA256:Tbacc/PuhD3ZSzJAKzicTyRjqyghzv9HP8uJo75isw4
  token GITHUB_TOKEN [dev] 15B · ghp_live…c123
```

点一行 = `vault.reveal(actor:"menu")`，所以 `keyland audit` 里看得出这一条是菜单栏点的。值进剪贴板时带一条 `org.nspasteboard.ConcealedType`（剪贴板管理器的通用约定：这是密码，别归档、别同步），并且默认 15 秒后清掉 —— **只在剪贴板内容还是我们的时候清**（判 `changeCount`），你后来复制的东西不会被抹掉；`--copy-ttl 0` 就是不清。

`ui smoke` 是给渲染层验收用的，不是隐藏开关（`--help` 里就写着）：填搜索框、弹菜单、点一行都能脚本化。为什么要它：截图这条路不可靠 —— 没有"屏幕录制"授权的进程调 `screencapture` 不报错，只给你一张全黑的图，于是结构靠 `--print-menu` 打文本、行为靠剪贴板与审计去查。

## 定期 job

没有队列，就一张 `job` 表。`serve` 与 `keyland ui run` 每 30 秒扫一遍 `run_at <= now`（`--tick` 可调），谁把那一行从 `pending` 改成 `running` 谁跑 —— 受影响行数就是锁，所以常驻的 agent 和你手跑的 `keyland jobs run` 同时醒着也不会跑两遍。

```
keyland jobs ls [--now TS]    # 排期、试了几次、上次失败的原因
keyland jobs run [--now TS]   # 把到点的 job 立刻跑一遍
```

两类：

- **`expiry-scan`（6 小时一轮）**：按 `expires_at` 在 **还剩 7 天 / 还剩 1 天 / 已经过期** 三档上各提醒一次。发过没发过记在库的 `meta` 表里，所以不刷屏；**去重的键里带着到期时间**，把到期时间往后改（`keyland expires NAME --expires …`）等于换个键，会重新提醒。提醒的内容只有名字与相对时间，永远没有值 —— 通知会进通知中心，那儿别的 app 也看得见。
- **`backup-prune`（一周一轮）**：把 `.klb` 按保留数剪掉（本地 14 份、iCloud 7 份，删的都是最旧的）。它只是把 `keyland backup` 已经在做的清理按时跑一遍，**不会自己发起备份** —— 备份要口令，把口令存在机器上等着自动备份等于把备份的边界拆掉。

实跑（一个 5 条条目、其中 2 条到期要留意的库）：

```
$ keyland jobs ls
KIND          STATUS   RUN AT               ATTEMPTS  LAST ERROR
expiry-scan   pending  2026-12-12 04:57:41  0         -
backup-prune  pending  2026-12-12 04:57:41  0         -

$ keyland jobs run
到期扫描：2 条要留意，这次新提醒 2 条
备份清理：删掉 0 份最旧的（本地留 14、云端留 7）
通知「keyland：OLD_API_KEY 已经过期」 default/dev · 已过期 559 天
通知「keyland：MEET_JWT 一周内要到期」 work/dev · 还剩 1 天

$ keyland jobs ls
KIND          STATUS   RUN AT               ATTEMPTS  LAST ERROR
expiry-scan   pending  2026-12-12 10:57:41  1         -
backup-prune  pending  2026-12-19 04:57:41  1         -

$ keyland jobs run
没有到点的 job，下一次排在 2026-12-12 10:57:41
```

**真通知要跑打包好的 `Keyland.app`**：`UNUserNotificationCenter` 硬要 bundle identifier，从终端裸跑的 `ui run` / `serve` 拿不到授权。这不是静默 no-op —— `ui run` 在菜单里明写一行"通知不可用"，`jobs run` 与 launchd 下的 agent 则把该发的打印出来（`keyland agent status` 指的那份 `agent.log` 里能看见）。

## 开关与更新

两个开关都存在库的 meta 里（跟着 `KEYLAND_HOME` 走，缺省都是开）：

```
keyland config                     看
keyland config menu-bar on|off     .app 起来时要不要菜单栏图标（关了就只跑 agent）
keyland config cloud on|off        允不允许往 iCloud 放（sync push / backup --cloud / export --icloud）
keyland update check               问 GitHub 有没有新版（只读公开 releases）
keyland link [PATH] [--force]      把自己软链到 PATH（默认 ~/.local/bin/keyland）
```

- `update check` 打 `api.github.com` 的公开 releases（不带本机信息，10 秒超时）；`update-check` 定期 job 每天也查一次，**有新版才发通知**（同版不刷屏，断网不打扰）。菜单栏有多新版时多一行，点了开发布页。比较规矩（含 prerelease 谁追谁）在 `UpdateCheck.swift`：稳定版用户不追 beta。
- `menu-bar off` 之后 `.app` 起来只跑 agent（HTTP/UDS/ssh 面照常）—— 一个 app，要图标、要常驻都行。菜单里也有"停用菜单栏"一行。
- `cloud off` 一关，`sync push` / `backup --cloud` 只落本地、`export ssh --icloud` 直接拒 —— 完全不碰 iCloud。

## 插件

外部脚本挂进来（写法见 [plugins.md](plugins.md)）：

```
keyland plugin ls                              装了哪些、各管什么种类、能不能跑
keyland plugin check [NAME]                    逐条验 manifest 与脚本形态，坏了报是哪条
keyland plugin steps [NAME] [--format TYPE] [--reason R] [--with-value]
keyland plugin health [--name N] [--notify] [--with-value]
keyland plugin call NAME HOOK [--name N] [--with-value] [--reason R]
```

- `rotate` 撞到"只能对方签发"的种类：没装插件给默认步骤（把 `issuer_url` 摆出来 + 要人贴），装了就跑插件的 `install` 钩子。
- 明文默认不递出去：插件要值得 manifest 的 `needs_value` 里声明 + 命令行 `--with-value`。自动路径（`jobs run`、`serve` 的 tick）**永远不递**。
- `health` 的 warn/error 走通知（命令行这一侧 = 打印），同一条不刷屏（去重键带 detail，detail 变了再提醒）。

## 给模型用（MCP）

```
keyland mcp [--allow-reveal]     stdio 上的 MCP 服务，客户端拉起子进程，一行一条 JSON-RPC
keyland mcp --print-config       打一段能贴进客户端的 mcpServers 配置（绝对路径与 env 填好）
```

14 个工具，默认**没有一个能读到明文**：`item_list` 给指纹与字节数，`item_add` / `token_generate` / `item_rotate` 收了值也不回显。唯一的明文出口 `item_get` 要本机用户带 `--allow-reveal` 重启这个服务才开（值进了对话就可能随提示送出这台机器）。工具失败回 `isError` + 一句能照着改的话，不是 JSON-RPC 错误。审计写成 `mcp:<客户端名>`，和 `cli:uid501`、`http:uds` 分得开。

协议是现行的 **2026-07-28**（版本随每条请求的 `_meta` 走、`server/discover` 发现），`initialize` 那一代的老客户端照接；认不了的版本回 `-32022`，不装懂。stdout 上只许有协议消息，日志走 stderr。

细节与客户端配置：[给模型用](mcp.md)。给只有 shell 的 agent 用的 skill 在 `skills/keyland/SKILL.md`。

## 还没实现的命令

`keyland run`（往子进程注入 env）、`keyland import …` —— 都不存在,现在跑会当成未知子命令报错。计划见 [roadmap.md](roadmap.md)。
