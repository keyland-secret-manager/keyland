# keyland — macOS 原生 SSH 密钥 / Token 保管器 设计

决策来源：`docs/RESEARCH.md` §23（为什么从"编排 Infisical 服务端"改成自研）、`spikes/s10/README.md`（官方 CLI 的真实请求面）。
本文是**决策完备**的实现说明：照着写就能开工，除非注明 INFERENCE，接口都是定的。

## 0. 已定决策（用户拍板）

| 项 | 取值 | 后果 |
|---|---|---|
| 名称 | **keyland** | 不复用 Infisical 名字/商标；wire 兼容 ≠ 自称 Infisical |
| 栈 | Swift 全栈 | SwiftUI 菜单栏 + NWListener + 自封装 libsqlite3 + CryptoKit + Security/CloudKit |
| Infisical 兼容 | 只读子集 | S10 实测：**只读只需 1 个端点**（§6），比预估更便宜 |
| 拓扑 | 只本机 | 127.0.0.1 + UDS，无 TLS、无账号体系、无配对 |
| 同步 | 单机 + 备份 | 加密快照 → iCloud Drive；恢复显式触发；不做实时多设备同步 |
| 静态加密 | 值列级 AEAD | KEK 在 Keychain，per-item DEK wrap；库结构可索引可搜索 |

## 1. 目标 / 非目标

目标（自用能天天用为验收线）：
1. SSH 私钥集中保管：加密入库、按需以 `0600` 落到 `~/.ssh/`、指纹一致、`ssh-add --apple-use-keychain` 可用；更进一步做 SSH agent 协议（`SSH_AUTH_SOCK` 指过来），私钥永不落盘。
2. Token/凭据：生成、按项目/环境分组、到期与轮换提醒、复制到剪贴板（带超时清除）、注入到子进程 env。
3. 官方 `infisical` CLI 用 `--domain http://127.0.0.1:<port>` 就能 `secrets export` / `run` 读到我们的库（wire-compatible）。
4. 备份可移植、可离线恢复；恢复必须能验证（不是"文件存在就算成功"）。
5. 本地审计真能查（谁在什么时候取了哪个 key）。

非目标（明确放弃，别在代码里留接口）：多用户/RBAC/组织、35 种云集成、PAM、PKI/动态密钥、folders、服务端多实例协调（队列/分布式锁）、Webhook、E2EE 客户端加密（我们的模型是"用户自己机器上的服务端加密"，直说不装）、跨平台（先 macOS）、Windows/Linux、`infisical init/login --method=user/agent`（§6 证明改不了地址，做不到）。

## 2. 形态与拓扑

```mermaid
flowchart LR
UI[菜单栏 UI<br/>SwiftUI] -->|UDS| AG[keyland agent<br/>常驻进程]
CLI[keyland CLI] -->|UDS 优先| AG
OFF[官方 infisical CLI<br/>--domain] -->|HTTP 127.0.0.1| AG
SSH[ssh / git / IDE<br/>SSH_AUTH_SOCK] -->|agent 协议 over UDS| AG
AG --> KC[Keychain<br/>KEK + API bearer]
AG --> DB[(SQLite WAL<br/>值列 AES-256-GCM)]
AG --> JB[jobs 表<br/>到期/轮换/备份]
AG --> FS导出[~/.ssh/*.id 0600<br/>ssh-add]
DB --> BK[AEAD 快照<br/>→ iCloud Drive]
```

- **两个可执行文件，一个进程模型**：
  - `keyland`（CLI，`/opt/homebrew/bin`）：`init/add/get/ls/export/run/backup/restore/serve`。除 `serve` 外都是短命令，连 UDS 干活。
  - `keyland.app`（菜单栏，`LSUIElement`）= `keyland serve` 的 GUI 宿主，唯一常驻；没装 .app 时用户也能 `keyland serve` 跑无头（launchd `LaunchAgent`）。
- 监听：UDS `~/Library/Application Support/keyland/agent.sock`（`chmod 0600`，accept 后用 `getpeereid` 校验 uid == 自己）；HTTP 只在 `serve` 时启，**绑 `127.0.0.1`，端口 0（随机）**，实际端口写 `~/Library/Application Support/keyland/port`（0600），供 CLI/UI/第三方拼 URL。
- 单实例：对 `agent.sock` 用 `flock`（`open` + `flock(LOCK_EX|LOCK_NB)`），拿不到就报错退出，防两个 serve 抢库。
- 没有队列：`jobs` 表 + 一个 `DispatchSourceTimer`（30 s tick）扫 `run_at <= now`。锁就是 `UPDATE ... SET status='running' WHERE id=? AND status='pending'` 的受影响行数——单进程内够用，不需要 advisory lock。

## 3. 数据模型（SQLite）

`PRAGMA journal_mode=WAL; synchronous=NORMAL; foreign_keys=ON; trusted_schema=OFF;` 迁移用 `user_version`。库路径 `~/Library/Application Support/keyland/vault.db`；`.db-wal/-shm` 一并算作敏感文件（0600 目录）。

```sql
meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)              -- install_id, retain_versions, last_backup_at
-- id 一律 TEXT(uuid 小写)：AAD 要绑 item_id，插入前就得知道 id；也省掉自增 id 的同步麻烦
project(id TEXT PRIMARY KEY, slug TEXT UNIQUE NOT NULL, name TEXT NOT NULL, created_at INTEGER NOT NULL)
item(
  id TEXT PRIMARY KEY, project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK(kind IN ('ssh_key','token','secret')),
  name TEXT NOT NULL,                       -- 明文（可搜索），不要把敏感名字放这儿
  public_hint TEXT,                         -- 明文指纹/前缀，UI 列表用；ssh 存 SHA256 指纹
  alg TEXT NOT NULL,                        -- 'AES-256-GCM'
  kdf_ver INTEGER NOT NULL,                 -- 目前 1
  wrapped_dek BLOB NOT NULL,                -- AES-GCM(KEK, DEK) 的 ciphertext||tag
  dek_nonce BLOB NOT NULL,                  -- 12 B
  cipher BLOB NOT NULL,                     -- AES-GCM(DEK, plaintext) 的 ciphertext||tag
  cipher_nonce BLOB NOT NULL,
  version INTEGER NOT NULL,                 -- 从 1 起
  expires_at INTEGER, rotation_due_at INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
  UNIQUE(project_id, kind, name)
)
item_history(id INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT REFERENCES item(id) ON DELETE CASCADE,
             version INTEGER, alg TEXT, kdf_ver INTEGER, cipher BLOB, cipher_nonce BLOB,
             wrapped_dek BLOB, dek_nonce BLOB,
             created_at INTEGER NOT NULL, reason TEXT)       -- 值轮换的历史；保留数 meta.retain_versions
job(id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT, payload TEXT, run_at INTEGER, status TEXT,
    attempts INTEGER DEFAULT 0, last_error TEXT, created_at INTEGER)   -- pending|running|done|failed
audit(id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, actor TEXT, action TEXT, project TEXT, item TEXT,
      kind TEXT, ok INTEGER, detail TEXT)   -- detail 里只允许指纹/长度，禁止明文
```
索引：`item(project_id, kind)`、`item(public_hint)`、`item_history(item_id, version DESC)`、`job(status, run_at)`、`audit(ts DESC)`。
项目寻址 slug 与 id 都认（Infisical 兼容层传的是 `projectId`）。
值永不入库明文，`secretValueHidden` 之类的上游概念不存在（我们本来就不返回密文以外的东西）。

## 4. 加密设计

- **KEK**：32 B `SecRandomCopyBytes`，存 Keychain generic password（`kSecClassGenericPassword`，service `com.keyland.kek`，account `kek`，`kSecAttrAccessibleAfterFirstUnlock`），永不导出到进程外。
- **恢复口令托管**（`Sources/KeylandCore/Recovery.swift`）：service `com.keyland.recovery`，account `<条目名>@<数据目录规范路径>`（与 KEK/bearer 同一套分区规矩），值是那条形如 `KhXhT6-23VwUm-cB3Bpa-vsqMLh` 的口令本身——它的作用只是让同机 `restore` 不必再问人，不是第二份加密副本。`--icloud-sync` 靠 `kSecAttrSynchronizable=true`；**同步条目与本机条目在 SecItem 查询里是两拨**（同步条目落在 iCloud keychain 域），所以 list/find/delete 都要按 `[false, true]` 各问一次再合并，只查一遍会把开了同步的口令当成丢了。`KEYLAND_INSECURE_KEK_FILE` 模式下改存 `<数据目录>/recovery.json`（0600），与 KEK 用同一个 dev 开关，好让自动化不碰钥匙串。
- **per-item DEK**：32 B 随机（`SecRandomCopyBytes`）；`wrapped_dek = AES-GCM(KEK, DEK, aad = "kl-kek-v1|" + item_id)`；`cipher = AES-GCM(DEK, plaintext, aad = "kl-item-v1|" + item_id + "|" + version)`。nonce 由 CryptoKit 生成（12 B），从 `combined` 里取；库里存 `ciphertext||tag` + 独立 nonce 列。
  **AAD 必须同时进 seal 和 open**：第一版漏了 seal 侧的 `authenticating:`，结果所有解密都失败——这类"绑定"只有两边都做才算存在（`EnvelopeTests.testCipherSwapAcrossItemsFails` 带正向对照，防止又变成"因为别的原因失败"）。
  AAD 不绑 `project_slug`：slug 可改，改了会让既有密文解不开。
- 为什么要 AAD 绑 id+version：把密文在行间搬（同机 root 或库被复制后改写）会直接解密失败，而不是安静返回别人的密钥。
- **轮换**：改值 → 新 DEK + 新 `version`，旧行进 `item_history`（默认保留 8 版，`meta.retain_versions` 可改）；只轮换 KEK → re-wrap 所有 `wrapped_dek`（值不动，O(n) 轻）。
- **派生用途隔离**：备份密钥 `HKDF(KEK, salt="keyland-backup-v1", info="aead")`，与 KEK 不同值、不同用途，别复用。
- 威胁边界（写进 UI 文案，别吹）：库文件泄露 ⇒ 只有密文；KEK 只在本机用户可解（换机器需 `.klb` 备份 + 新机重建 KEK，见 §8）；本机 root/同用户进程能读 Keychain（Apple 的 ACL 只治应用程序，不治同 uid）——所以真正防的是"丢文件/备份外流"，不是"这台机器已经被完全攻陷"。
- 升级余地：`kdf_ver` 与 `alg` 留着，将来可换 SE 包装或加口令二次派生（用户口令 → KEK2 wrap KEK），不影响现有行语义。

## 5. 明文生命周期

- 解密只在 agent 进程内存；用完 `Data` 缓冲显式 `resetBytes(in:)`。局限要写清：Swift `Data`/`String` 的临时拷贝不可控，清零是尽力而非保证（INFERENCE：想做到强保证得全程 `UnsafeMutableRawPointer` + 自定义缓冲区，M2 之后再评估）。
- `keyland run -- NAME=... -- cmd args`：agent 解密 → 通过 fork/exec 的 `envp` 注入，父进程不落盘、不打印。
- `keyland export ssh --name github --dest ~/.ssh/id_github`：写文件 `O_CREAT|O_EXCL|0600`（已存在则拒绝，除非 `--force`），写完立刻 `chmod` 前用 `fchmod`（避免 umask 窗口）；可选 `--ssh-add` 走 `ssh-add --apple-use-keychain`。
- 剪贴板：`NSPasteboard` 写入 + `DispatchWorkItem` N 秒（默认 15 s）后清空，且只在内容仍是自己时清。
- 审计：所有 `get/export/run/ssh-agent 请求签` 落 `audit`，只记指纹与长度。

## 6. API 面

自有 API（Bearer token，首启生成存 Keychain service `com.keyland.api.token`；HTTP 与 UDS 共用同一套 handler，UDS 额外免 token——文件权限即凭据）：

```
GET  /v1/health                     -> {status:"ok",version,install_id}
GET  /v1/projects                   POST /v1/projects        PATCH/DELETE /v1/projects/:slug
GET  /v1/items?project=&kind=       POST /v1/items           GET/PATCH/DELETE /v1/items/:id
GET  /v1/items/:id/reveal           -> 明文（只有 UDS 允许；HTTP 上默认 403，见下）
GET  /v1/ssh/keys                   POST /v1/ssh/export      POST /v1/ssh/agent/identities
GET  /v1/audit?q=&since=            GET  /v1/backups         POST /v1/backups   POST /v1/backups/restore
POST /v1/items/:id/rotate
```
HTTP 侧默认**禁止 reveal 类操作**（返回指纹），明文出口只给 UDS（同 uid 进程）+ Infisical 兼容端点（那是用户显式开的功能，行为与上游一致）。

Infisical wire 兼容（S10 一手抓包，`spikes/s10/captured/`）：

| 端点 | 用它的命令 | 我们的最小实现 |
|---|---|---|
| `GET /api/v4/secrets?projectId&environment&secretPath&recursive&includeImports&includePersonalOverrides&expandSecretReferences` | `secrets export`（4 种格式）、`secrets get`、`run`（含 `--path/--recursive/--expand`） | 返回 `{"secrets":[{"secretKey":K,"secretValue":V}]}`，`imports` 可缺；多余元字段 CLI 不看 |
| `POST /api/v1/auth/universal-auth/login` `{clientId,clientSecret}` | `login` + token 交换路径 | `200 {"accessToken":"<opaque>"}`，token 即我们的 bearer |
| `GET /api/v1/identities/details` | `login status` | 返回我们那个 bearer 对应的身份摘要 |
| `GET /api/v1/projects/<id>` | `projects get`、`environments get`（环境直接取 `project.environments`，无独立端点） | `{id,name,slug,environments:[{id,name,slug}]}` |
| `POST /api/v3/secrets/raw/<KEY>` / `DELETE /api/v3/secrets/raw/<KEY>` | `secrets set`/`unset`（0.45.19 顶层已改名到 `secrets-manager secrets …`） | 写路径；`DELETE` 参数在 **body**，无 query |

兼容层注意（S10 实测）：
- token-auth 就是 `Authorization: Bearer`，**零次认证交换**；CLI **从不打 `/api/status`**，也从不发 `X-Infisical-*`；`--domain` 带不带 `/api` 都打 `/api/...`；`Accept-Encoding: gzip` 但接受未压缩响应。
- 错误体里的 `message` 会原样进用户终端 ⇒ 报错文案别写"不是 Infisical 服务器"这种废话，写"project not found: X"。
- 不兼容且不修：`init`、`org list`、`service-token create`、`login --method=user`（走浏览器 + `/api/v1/admin/config`、`POST /api/v1/auth/token`）；`agent` 硬编码 `https://app.infisical.com`，`--domain`/env/配置都改不动 ⇒ 官方 agent 不可能指到本机（所以我们自己做 agent，见 §7）。
- `projectId` 与 `slug` 两套寻址都存在：兼容层接受 `projectId` 值同时匹配我们的 `project.id` 与 `slug`，省掉用户配 id。

### 6.1 M2 落地后的实际面（`Sources/KeylandCore/Agent.swift` + `Listener.swift`）

监听：`127.0.0.1:<port>`（`--port`，缺省让内核挑）+ `agent.sock`（0600）。同一数据目录 `flock(agent.lock)` 只允许一个 agent；port 文件 0600。TCP 面**必须**带 bearer（`ConstTime` 比），UDS 面免 bearer（文件权限即凭据）。M3 起再加第三条 `ssh.sock`（0600，说的是 OpenSSH agent 协议，§7）——它跟 `agent.sock` 不共用端口，协议完全不同。

| 面 | 端点 | 说明 |
|---|---|---|
| TCP | `GET /v1/health`、`GET /api/status` | 唯一免认证的，不吐任何值（`keyland url` 用它探活） |
| TCP | `GET /api/v4/secrets` | 唯一必需的读端点；`imports` 恒 `[]`；`secretPath != "/"` → 404 `SecretPathNotFound`（我们没有目录概念） |
| TCP | `POST /api/v1/auth/universal-auth/login` | **在 bearer 校验之前**——它是"拿 token"的端点，卡在读 bearer 后面就没意义；自己验 `clientSecret == bearer` |
| TCP | `GET /api/v1/identities/details`、`GET /api/v1/projects[/<ref>]` | 后者喂 `projects get` 与 `environments get`（环境列表 = `dev` ∪ 库里出现过的） |
| UDS | `GET /v1/health`、`/v1/projects`、`/v1/items`、`POST /v1/reveal` | `reveal` 只在这条面上存在；TCP 上 `/v1/*` 一律 404（连"存在"都不承认） |
| UDS | `GET /v1/ssh/identities`、`POST /v1/ssh/unlock`、`POST /v1/ssh/lock` | ssh agent 的身份状态（谁能签、为什么不能签）与口令解锁入口；`keyland status`/`unlock`/`lock` 就是问它（问 `ssh.sock` 问不到，那儿只会说 agent 协议） |
| — | 写端点一个都没有 | `compat=subset` 就是只读；写走 `keyland` CLI |

实现细节（都是踩出来的）：
- **bearer 必须是 JWT 形状**：官方 CLI 的 `login status` 直接把它当 JWT 解析，三段都不是就报 `token is malformed: token contains an invalid number of segments`。所以我们铸 `header.payload.<32B 随机>`，claims 里给 `iat/exp/identity_id/organization_id`。**签名段是随机数**——整串本身就是凭据，claims 不许当可信输入；将来要自校验或短命令牌再换 HKDF(KEK) 的 HMAC（`Sources/KeylandCore/Bearer.swift`）。
- `{NAME}` 插值照上游语义做：`{X}` 取同项目同环境条目、`{{X}}` 是字面 `{X}`、找不到的原样留着、绕圈/超过 8 层也原样留着（官方是报错，我们选"不吞值也不炸"）。`expandSecretReferences=false` 就不展开。
- 同名条目跨环境是**合法**的 ⇒ 唯一键是 `(project, environment, kind, name)`；schema 还是 v1（没发布过就地改），环境名列 `environment TEXT NOT NULL DEFAULT 'dev'`，缺省名沿用 CLI 的 `dev` 省掉映射。
- 审计里 `reveal` 的 detail 带 `env=`：同名不同值的情况下只记名字等于没记。
- socket 用 POSIX 手写（两条 accept 线程 + 串行 work 队列 ⇒ Vault 不并发），不引 Network.framework：只需要 bind/accept/定长体/写回/关闭，且 `Content-Length` 之外不支持 chunked（抓包确认 CLI 用 `Connection: close`）。头超 32 KiB、体超 1 MiB 直接拒。

CLI：`keyland serve [--port N]`、`keyland url [--print-env]`、`keyland ssh-sock [--print-env]`、`keyland token [--rotate]`、`keyland unlock|lock NAME`、`keyland recovery [ls|show NAME|rm NAME]`、`keyland agent install|uninstall|status`。`--print-env` 模式**只打 `export` 行**（多一行裸 URL 就会被 zsh 当命令执行），失败路径一律走 stderr + 退出码 2，否则 `eval "$(...)"` 会被提示语打成语法错误。开机自启是**显式**的 `agent install`（往 `~/Library/LaunchAgents/com.keyland.agent.plist` 写，程序路径写死成 realpath 后的绝对路径，`KEYLAND_HOME` 与 dev KEK 开关原样带进 plist），不在 `init` 里偷偷塞。

接官方 CLI 的正确姿势（0.45.19 实测；`-o` 是**输出文件名**不是格式！）：

```sh
keyland serve &
eval "$(keyland url --print-env)"
infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev -- printenv GITHUB_TOKEN
```

### 6.2 菜单栏 UI 的读路径与 view-model 契约（M4）

进程形态沿用 §2 那句话：`keyland.app`（`LSUIElement`）**就是** `keyland serve` 的 GUI 宿主 —— 一个进程同时握着监听套接字、`SSHKeyring` 的内存态和 `NSStatusItem`。所以 UI **不绕 UDS 问自己**，直接读同进程的 `Vault` / `SSHKeyring`；CLI 侧照旧走 UDS。理由：agent 才有"内存里解锁了哪些签名材料"，UI 另起进程读库就看不到谁能签、为什么不能签，还得多发一套 bearer。

- **view-model 是纯函数**，不碰 AppKit：`MenuModel.build(vault:keyring:now:query:expiringWithin:)`。`keyland ui dump [--json] [--query Q] [--now TS]` 把它原样打出来 ⇒ 列表 / 搜索 / 到期这三件事在没 GUI 的 CI 里就能验收（§11 M4 的验收项），渲染层只是把这个结构摆成 `NSMenu`。
- **刷新时机 = 打开菜单那一刻重建**，不轮询、不上 FSEvents。写动作大多来自别的进程（CLI），而用户看到变化的时机就是点开菜单；为这个上 WAL 变更通知 + 去抖不值。
- **行内容**：`kind / name / publicHint / environment / 字节数 / 到期状态`。字节数用 `Item.valueByteCount`（密文长度减 16 B tag），**列表全程不解密**。
- **到期只看 `item.expiresAt`**（unix 秒，NULL = 永不过期）：`expired` < now，`dueSoon` ≤ now + 7 d。判定与格式化只有 `Expiry.state(_:now:)` 一处，UI 和定期 job 共用，别各写一份。`rotation_due_at` 库里恒 NULL（`Vault.addItem` 根本不收这字段，见 `Backup.swift:299`），所以 UI 不显示它 —— 要么补 CLI 开关要么删列，记在 §13。
- **复制** = `vault.reveal(item:actor:"menu")` ⇒ 进 `audit` 表，actor 新值 `menu`（与 `cli:uidN` / `ssh-agent` / `restore` 并列）。`NSPasteboard` 没有系统级"到点自动清"，所以自己起定时器，`changeCount` 还是我们的时候才 `clearContents()`（否则会把用户后来复制的东西清掉）；同时按社区约定附一条 `org.nspasteboard.ConcealedType`，免得别的剪贴板管理器把密码当普通内容归档。
- **通知状态是菜单里的一行检测**（`通知：允许（横幅｜声音 开）` / `被关了` / `还没允许` / `不可用（没有 bundle id）`）。`CenterNotifier.line` 一份文案源，`ui notify` 与菜单共用；`start()` 里预问一次、`menuWillOpen` 每次再问，回话变了就重画那一个 `NSMenu` 实例（`populate` 跑在预问回话之前，不重画这一行永远进不去菜单 —— 第一次就踩了这个：dump 里没有）。`ui smoke --print-menu` 走 `refreshNotifyStatus { dump }` 等回话再打，不赌异步。
- **通知**走 `UNUserNotificationCenter`，而它**硬要求 bundle identifier**（非 bundle 进程拿不到授权；而且 bundle 还得先 `lsregister -f` 注册进 LaunchServices —— 没注册时 `requestAuthorization` 直接回「Notifications are not allowed for this application」，连授权框都不弹，实测）。三种"通知没来"的表现完全一样：没打包、没注册、用户点了不允许，所以 `keyland ui notify` 挨个问一遍（bundle id / 授权状态 / 横幅与声音），`--send` 发一条真通知走同一条路，所以裸二进制里这条就是不可用：`ui run` 在菜单里明写一行"通知不可用"，`serve` 与 `keyland jobs run` 把该发的打印出来（launchd 下落在 `agent.log`），不做静默 no-op。提醒由 `Jobs.swift` 的定期 job 触发 —— **没用 launchd `StartCalendarInterval`**（§12 原来的想法）：`serve` / `ui run` 本来就是唯一常驻进程，进程内 30 秒 tick 扫 `job` 表（§2）比多装一个 LaunchAgent 少一处状态，`keyland serve --tick N` 还能把 tick 调短好验收。到期分三档（还剩 7 天 / 还剩 1 天 / 已过期）各提醒一次，发过没发过记在 `meta` 表里，不刷屏；**键里带着 `expires_at`**，所以把到期时间往后改（续期）等于换个键，会重新提醒。提醒的内容只有名字与相对时间，永远没有值。插件钩子那套（用户提过的 install/uninstall 与续期 hook）在 M5，这块只把"到期"当一种健康检测喂给它。

### 6.3 MCP 面（M5-2，`MCP.swift` + `MCPTools.swift`）

给模型用的第三张脸（前两张：CLI 走 UDS、HTTP/UDS 的 Infisical 兼容面）。传输是 stdio，一行一条 JSON-RPC，客户端拉起子进程 —— 所以 `MCPServer` 是 **class 且一个会话一个实例**：客户端在握手/任意请求里报的 `clientInfo.name` 要存下来写审计，struct 改不了（第一次写成 struct，`self is immutable` 直接编译不过）。

- **它存在的理由是权限有地方落地**，不是"让模型少打几条命令"。CLI 的输出模型也读得懂，但审计只会写 `cli:uid501`，且没有任何一处能声明"这个动作模型不许做"。现在 MCP 的审计是 `mcp[:<客户端名>]`，和 `cli:uidN` / `http:uds` / `ssh-agent` / `menu` / `restore` 并列。
- **明文只有一道出口**：`item_get`，默认拒（`--allow-reveal` 才开，开关是本机用户的一次决定，模型改不了）。理由写在工具描述里也写在 `docs/mcp.md`：值进了对话就可能随提示送出这台机器，那已经不是"本机读取"。其余工具只给 `publicHint`（头 8 尾 4 / `SHA256:`）、字节数、版本、到期状态 —— 够认条目，不够把凭据带走。写入类（`item_add --format` / `token_generate` / `item_rotate`）**收了值也不回显**，现造的凭据只落库。
- **形状校验跟 CLI 同源**（`Tokens`）：`item_add` 带 `format` 先验形状，`force` 才放行；`kind=ssh_key` 真解析私钥并自动填 `SHA256:` 指纹。`value_from_file` 是故意留的入口，值不必经过对话。
- **协议**：现行 2026-07-28 —— 版本随每条请求 `params._meta["io.modelcontextprotocol/protocolVersion"]` 走，`server/discover` 是发现方法，`initialize` 可选。认不了的版本：`_meta` 那条路回 `-32022` 并附 `supported`/`requested`；`initialize` 那条路**不报错**，答我们自己支持的版本让客户端自己决定走不走（老规范就是这么定的，两种语义别搞混，测试 `testUnknownProtocolVersionRejectedNotIgnored` 各测一半）。`tools/list` 带 `resultType:"complete"` / `ttlMs` / `cacheScope:"private"`（条目名与指纹是本机私有数据，不许共享缓存）。工具失败走 `result.isError` + 一句能照着改的话，`-32602` 只留给"没有这个工具"。
- **stdout 是协议通道**：日志一律 stderr（`MCPServer.log`），EOF 即优雅退出。这条是规范的 MUST NOT，违反了表现是客户端随机解析失败，极难查，所以 `run()` 里除了 `handle` 的返回值什么都不写。


## 7. 自研 SSH agent（M3，杀手特性）—— 已落地

两条 socket 各说各的话：`agent.sock` 说 JSON/HTTP-over-UDS，`ssh.sock` 说 OpenSSH agent 协议。"同一 socket 上按首 4 字节分发"是不可行的 —— agent 的长度字段和 HTTP 方法的首字节会撞，所以物理分开。`SSH_AUTH_SOCK` 用 `eval "$(keyland ssh-sock --print-env)"` 设。

| 消息 | 我们的答 |
|---|---|
| `REQUEST_IDENTITIES` (0x0b) | 库里 `kind=ssh_key` 里**现在能签的** ed25519 条目 + `ssh-add` 临时加的；comment 写成 `keyland:<project>/<env>/<name>`，用户在 `ssh-add -l` 里能看出身份来自哪条 |
| `SIGN_REQUEST` (0x0d) | `Curve25519.Signing` 签原始 blob；带 `SSH_AGENT_FLAG_CONFIRMATION` 拒（没有确认 UI）；库里有条目但签不了 ⇒ 回 `AGENT_FAILURE` 并记一条 `agent_denied` 审计 |
| `ADD_IDENTITY` (0x17) / `REMOVE_IDENTITY` (0x18) / `REMOVE_ALL_IDENTITY` (0x19) | 只动**内存里临时的**那批；库里的条目 agent 无权增删（问 `keyland` 本身，走 `agent.sock` 那面） |
| `EXTENSION` (0x1b) | `extensions-query@openssh.com` 答能力表（就三项）；其余一律 `EXTENSION_FAILURE` (28) |
| 其它 | `AGENT_FAILURE` (0)，连接留着（真客户端会接着问别的东西） |

安全边界，都是有意为之、别当 bug 修：

- **只签 ed25519**。库里照样能存 rsa/ecdsa（M1 的解析/导出不受影响），但 agent 不列它们 —— 不列就不会被 `ssh` 挑中，也就不会"看着支持、签出来的东西服务器不认"。RSA/ECDSA 签名仍是 §13 未决项。
- **带口令的 key 默认不列**：`openssh-key-v1` + bcrypt 是真加密，没口令连公钥标量都推不出来，想列也列不了。要用先 `keyland unlock NAME`（口令只进内存，`--ttl` 到点自动收回，`keyland lock` 立刻收回）。另一条路是 `add --passphrase-from-*`：存的时候就用口令解出明文再入库（口令本身不进库，见 `RESEARCH.md` S7）。
- `ssh-add` 临时加的条目**不落库**，agent 退出就没了；库里已有的 key 被 `ssh-add` 再塞一遍算成功但不重复登记（否则 `ssh-add -l` 出现两条一模一样的身份）。
- `ssh-add -D` 会打 `All identities removed.` —— 那是客户端的措辞，临时条目才真的没了，库里条目仍在（`keyland status` 看得见）。
- `session-bind@openssh.com` 答 `EXTENSION_FAILURE`：它验完 host 签名之后只用来喂 `restrict-destination-v00` 那套目标约束，而我们连 `SSH2_AGENTC_ADD_IDENTITY_CONSTRAINED` 都拒。假装收下等于给一个不打算兑现的保证。
- `confirmationRequired` 之类的约束直接拒，而不是"存下来但不执行"。
- 每次签名进 `audit`（`actor=ssh-agent`，`action=agent_sign`，detail 带指纹与被签数据长度）—— 谁在什么时候用哪把 key 连了哪台机器，全留痕。

协议事实（`PROTOCOL.agent` + 实测）：分帧是 `uint32 长度 + payload`，长度不含自己；**应答也必须分帧**（漏了长度头 `ssh-add` 立刻 `invalid format`，见 §14）；`SSH_IDENTITIES_ANSWER` 的 count 是 `uint32`（文档写 `uint` 别信），每条 `string blob` + `string comment`；签名应答是 `string` blob。帧长上限 256 KiB，超了就断开 —— agent 协议没有"拒收单帧"的说法。

## 8. 备份 / 恢复

- `keyland backup`：把整个库导出成自有格式 `.klb`（magic + header：install_id、schema_ver、created_at、item 计数；body：明文 JSON 的 item 列表（含私钥明文！备份必须有明文才能跨机）→ `AES-256-GCM(HKDF(KEK,"backup"))` + HMAC 头）。**必须同时给出恢复口令路径**：如果只靠本机 KEK，备份换机就废。方案：备份密钥实际是 `HKDF(KEK XOR 用户口令? )` 太花——**定为**：`keyland backup` 要求 `--passphrase`（或生成一次性口令并打印一次），用 `Argon2id?`（无三方库 ⇒ 用 `CryptoKit` 没有 Argon2 ⇒ `PBKDF2-HMAC-SHA512`，600k 轮，salt 随机 16 B 存 header）派生备份密钥；KEK 不参与。好处：备份自洽、可跨机、与本机解绑；代价：口令强度直接是安全边界（UI 要显眼）。
- 落地：`~/Library/Application Support/keyland/backups/` + 复制到 iCloud Drive（`~/Library/Mobile Documents/com~apple~CloudDocs/keyland/`）。macOS 27 上读回必须 `startDownloadingUbiquitousItem` + 轮询 `ubiquitousItemDownloadingStatusKey`（`RESEARCH.md` §19：`brctl` 已失效）。
- `keyland restore --from <file> [--passphrase] [--dry-run]`：解密 → 逐条校验（ssh 项跑 `ssh-keygen -y` 推公钥 == 存的 `public_hint`）→ 全部通过才写库（写前先自动做一次 pre-restore 快照）。实测参照：备份 0.43 s、删库恢复 14.5 s（`RESEARCH.md` S5）。
- 保留策略：默认最近 14 份本地、iCloud 最近 7 份；job 表里定期跑。

## 9. 导入

- `keyland import ssh-dir [--dest-glob '~/.ssh/id_*']`：扫私钥，`ssh-keygen -y`/`-lf` 取指纹，`--strip-passphrase` 可选（把 passphrase 存成同一 item 的子字段），**导入后是否删原文件由用户显式 `--delete-source`**。
- `keyland import infisical --domain URL --token-env VAR --project SLUG --env dev`：直接调官方 `infisical secrets export --format=json`（S10 证明只需 1 个只读端点 ⇒ 我们自己那 1 个端点也支持反向被它读），把 K/V 落成 `secret` 项。
- `keyland import 1password`（可选，`op` CLI 存在时才开）。

## 10. 签名与 Keychain 前提（实测过，别撞第二次）

- Keychain 单项 ≈1 MiB 上限（`RESEARCH.md` §4）——我们的值都在 KB 级，但要写校验（>900 KB 直接报错而不是被系统截断）。
- **未签名/重编译后的二进制访问 Keychain 会弹 SecurityAgent 并阻塞**（§5/§12）⇒ CI 与本地开发都用固定 identity 签名（`codesign --force --sign "Apple Development: ..." --options runtime` + entitlements：`com.apple.security.get-task-allow=false` 发布、沙盒先**不开**（iCloud Drive 路径访问与 UDS 需非沙盒更省事；沙盒化留作 M4 之后的安全升级，届时走 `com.apple.developer.icloud-services` = CloudDocuments）。
- 发布签名 = Developer ID + notarization；bundle id 前缀要换成用户真实 team（现在是 `com.keyland.*` 占位）。
- **M0 实测补充**：这台机器 `security find-identity -v -p codesigning` = **0 valid identities**，所以只能验"同一构建内创建 + 读取"这条路：`keyland init`（SecItemAdd 建 KEK）→ `add` → `get` 全部 rc=0、无阻塞、`Keychain com.keyland.kek/kek` 正常可用 ⇒ 未签名二进制的弹窗代价发生在**换构建之后**（§12 已记录），M0 未复现。拿到签名身份前要固定用同一个构建产物跑自动化。
- **M3 又撞了一次，症状值得记**：改了代码重新 `swift build` 之后再动真 Keychain，CDHash 变了、老条目的 ACL 不认新二进制 ⇒ 访问被 SecurityAgent **弹窗阻塞**。launchd 里的 agent 表现为 `state = running`、pid 在、但没有 socket、`agent.log` 一个字不写，`pgrep -x SecurityAgent` 能看到在等授权。处置：`security delete-generic-password -s com.keyland.kek -a 'kek@<规范路径>'` 再 `keyland init`。CI/自动化要么固定签名身份，要么用 `KEYLAND_INSECURE_KEK_FILE`。
- KEK 与 bearer 在钥匙串里**按数据目录分区**（账号 `kek@/private/tmp/kl-la` 这种，`KeychainScope`）：以前是固定账号，两个 `KEYLAND_HOME` 会共用同一把主密钥。
- 因此留了一个显式开发后门：`KEYLAND_INSECURE_KEK_FILE=<path>` 把 KEK 存 0600 文件，每次调用都打警告。它是给测试/无签名开发机用的，不是产品模式。

## 11. 里程碑与验收（每项都要跑绿才算完）

| | 内容 | 验收（可执行） |
|---|---|---|
| M0 ✅ | Core：Keychain KEK + wrap/unwrap + SQLite store + CLI `init/add/get/ls` | 重启进程后取回一致；AAD 改 1 bit ⇒ 解密必须失败；`vault.db` 里 `strings` 搜不到明文；`stat` 目录 0700/文件 0600 |
| M1 ✅ | `kind=ssh_key`：解析校验 + 导出 + `ssh-add --apple-use-keychain` | `ssh-keygen -y` 推得的公钥指纹 == `public_hint`；导出文件 mode 精确 `0600`；对真实 sshd（本机 or 容器）`ssh -T` 成功（补 `RESEARCH.md` 里欠的 S7） |
| M2 ✅ | Infisical 兼容只读子集 + 常驻 agent | `infisical secrets-manager run --domain=http://127.0.0.1:PORT --projectId=… -- printenv K` 打出我们库里的值；`secrets export --format=json/dotenv` 同（0.45.19 命令名带 `secrets-manager`，`--format` 才是格式） |
| M3 ✅ | OpenSSH agent（先 ed25519） | `SSH_AUTH_SOCK=…/ssh.sock ssh -T git@github.com` 成功且 `~/.ssh` 无私钥落盘；`audit` 里有每次签名 |
| M4 | 菜单栏 UI + 备份/恢复 + 定期 job | UI 列表/搜索/复制/到期；恢复后指纹全对；iCloud 文件在别的机器上能 `restore`（手动验一次即可） |
| M5 | token 特性 | 生成器只在"接收方是我们自己"的那几类（hex/webhook secret/base64url/base62）；GitHub PAT、AWS、Stripe、JWT 只校验形状（本地造的形状对但没人认，见 `Tokens.swift` 顶部注释）；`expires_at` 到期前 7/1 天发 `UNUserNotification`；轮换写 `item_history`，`keyland history` 看版本 |

INFERENCE 工作量：M0–M2 全职 2–3 周；M3 +1–2 周（agent 协议 + RSA/ECDSA 签名实现）；M4 +1–2 周；M5 +1 周。

## 12. 依赖与打包

零第三方 SwiftPM 依赖（安全工具的供应链考虑）：
- SQLite：`systemLibrary` target `CSQLite`（`link "sqlite3"`，SDK 自带 `sqlite3.h`），不引 GRDB。
- HTTP：`Network.framework` `NWListener` + 自己写 HTTP/1.1 解析（我们只收 `Content-Length` 的定长体，不支持 chunked 请求；响应 `Connection: close`，避免 keep-alive 状态机）。
- 加密：`CryptoKit`（`AES.GCM`、`HKDF`、`Curve25519.Signing`、`P256/P384/P521`、`ChaChaPoly`）。**Apple 的 CryptoKit 没有 PBKDF2/Argon2** ⇒ 备份口令派生走 `CommonCrypto` 的 `CCKeyDerivationPBKDF`（`kCCPBKDF2` + `kCCPRFHmacAlgSHA512`，`Backup.swift:115`），系统库零依赖，`Cipher.swift` 本来就在用它 —— 已定，不引 `swift-crypto`。另一条不相干的：OpenSSH 私钥口令要的是 `bcrypt_pbkdf`（Blowfish 版，CommonCrypto 也没有），自己实现在 `BcryptPBKDF.swift`，P/S 表从 OpenSSH `openbsd-compat/blowfish.c` 机器抽取。
- 打包（已落地，`Scripts/build-app.sh`）：SwiftPM `release` 构建 → 拼 `.app`（`Contents/MacOS/keyland` + `Info.plist`(`LSUIElement`, `com.keyland.app`) + `Resources/AppIcon.icns` + `Resources/MenuBarIcon.png`）→ `codesign`（默认 ad-hoc，`--identity` 换成 Developer ID）→ `lsregister -f` → 可选 `--install` 装进 `/Applications`。图标来自设计稿 `icons/`：`icon-full.svg`（深色方砖 + 白色钥匙 + 渐变 `>_`）出 `AppIcon.icns`，`icon-simple.svg`（单色）出菜单栏那份（template 图，深浅色系统自己染）。两份共用一套几何；它绕 `(128,128)` 转 -45°，而图形自己的包围盒中心在 `(98.3, 109.6)` —— 不补 `translate(29.7 18.4)` 就整体偏左上（实测过的坑，量出来墨迹中心 127.5/127.5 才算正）。SVG→PNG 走 `Scripts/render-icon.swift`（AppKit 自带 SVG 解码，不引第三方；不认 `currentColor` 这个 CSS 关键字就显式给 `--color`），手绘的 `Scripts/make-icon.swift` 已删。版本号只有一处真值（`AgentRouter.version`），脚本让二进制自己报，不抄第二份。**发版链路（`.github/workflows/release.yml`）**：打 tag `v0.1.0` 触发，先把 tag 与 `AgentRouter.version` 对一遍（不一致就失败——发一个 tag 说 0.1.1、`keyland version` 报 0.1.0 的东西出去是最难查的那种），再 `swift test` → `build-app.sh` → 出 `keyland-<v>-macos-<arch>.tar.gz`（裸 CLI）+ `Keyland-<v>.app.zip`（`.app` 必须 `ditto -c -k` 压，普通 zip 丢签名要的扩展属性）+ `SHA256SUMS`，`gh release create` 发出去。**不签名不公证**（Developer ID 未到位）：产物是 ad-hoc，下载侧要 `xattr -dr com.apple.quarantine`，且 CDHash 随重编译变 ⇒ 钥匙串会重新弹授权。Homebrew cask 后续（本地先 `brew install --HEAD` 不做）。最低系统：macOS 14（`AES.GCM`/`HKDF` 10.15+ 就够，但 NWListener/通知/CI 目标取新）。

## 13. 风险与未决

1. **备份口令是唯一边界**（§8 定的方案）——口令弱 ⇒ 备份外流即全丢。缓解：默认强制 20+ 字符随机口令并提示打印/存密码管理器；考虑 `--no-passphrase`（KEK 派生，仅限同机灾备）双模式。
2. Keychain ACL 弹窗在开发期会卡自动化：所有 CI/本地脚本统一用同一 identity 签名；一旦换 identity 会重新弹窗（实测 §12）。
3. RSA/ECDSA SSH 签名要手写字节布局（`ssh-rsa` blob + `SecKeyCreateSignature` 的 DER↔raw 转换）——最容易出错的一块，单列测试用 `ssh-keygen` 交叉验证。**M3 只交付了 ed25519**：agent 干脆不把 rsa/ecdsa 条目列给 ssh（不列就不会被挑中），存储与导出照常；补上签名前别把它们提前放出去。
4. 明文内存清零只是尽力（§5），若要做到强保证需要自定义敏感缓冲；M2 后评估。
5. HTTP 端口随机 ⇒ 第三方脚本要拼 URL：CLI 提供 `keyland url` 输出 `http://127.0.0.1:PORT/api`，并在 UI 里常驻可复制。
6. 不实现 `infisical agent` 兼容（地址硬编码上游，物理上不可能）；用户若依赖官方 agent，迁到我们的 `SSH_AUTH_SOCK`/`keyland run`。
7. `RESEARCH.md` 是上游调研档案，产品文档只写本文件；两者不要互相抄实现细节。
8. `rotation_due_at` 是个空列：schema 有、备份带、恢复落不回（`Vault.addItem` 不收这个字段）。M4 二选一 —— 补 CLI `--rotate-in` 并在 UI 里当第二种到期显示，或者干脆删列。UI 现在不显示它，`ui dump` 也不带（省得看着像有）。
9. `ui dump` 默认**不问** ssh 状态：`SSHKeyring.status()` 会顺手把过了 TTL 的 unlock 收掉（和 agent 的周期清理同一个函数），只读命令不该有这个副作用，所以挂在 `--ssh` 上。真菜单栏（常驻进程里的 `keyring`）没这个问题。

## 14. 实现进度

**M0 已完成**（2026-12-08）。代码：`Package.swift` + `Sources/CSQLite/`（系统 sqlite3 modulemap）+ `Sources/KeylandCore/{Util,Keychain,Crypto,SQLiteDB,Paths,Store}.swift` + `Sources/keyland/main.swift`（CLI：`init/status/project add|ls/add/ls/get/rm/audit/version/help`）。测试：`Tests/KeylandCoreTests/{EnvelopeTests,StoreTests}.swift`，23 例全绿。

M0 验收对照（都是跑过的，不是设计意图）：

| §11 的验收项 | 结果 |
|---|---|
| 重启进程后取回一致 | ✅ 测试里换 `Vault` 实例重开同一个库文件；CLI 多次进程调用同样通过 |
| AAD 改 1 bit ⇒ 解密失败 | ✅ `testSingleBitFlipFails`（值的与 DEK 的密文各翻 1 bit）+ `testTamperedRowInDBFails`（直接 `UPDATE` 库里的 `cipher` 列，并且留下 `ok=0` 审计）+ `testCrossRowCipherSwapFails`（整行六元组搬到另一条 item） |
| `vault.db` 搜不到明文 | ✅ `testPlaintextNeverHitsDiskFiles` 同时扫 `vault.db`/`-wal`/`-shm`；CLI 实测 `grep -c` 三个文件都是 0 |
| 目录 0700 / 文件 0600 | ✅ `testDirIsPrivate` + CLI 实测 `stat`：目录 700、`vault.db` 600、KEK 文件 600、`--out` 导出 600（进程启动即 `umask 0077`） |

真 Keychain 路径也跑过：`KEYLAND_HOME=/tmp/kl-kc keyland init|add|get`（不设 `KEYLAND_INSECURE_KEK_FILE`）rc=0，KEK 落在 `com.keyland.kek/kek`，跑完已删除。

写 M0 时踩到并修掉的两个真 bug（别回退）：
1. `AES.GCM.seal` 忘了带 `authenticating:`，而 `open` 带了 ⇒ 任何解密都失败；所有"期望抛错"的用例当时是假绿，靠加了正向对照（同一份密文用正确参数必须能解开）才暴露。
2. `Data` 切片共享底层 buffer：`box.ciphertext` 直接 `append`/`subdata(in: 0..<n)` 会错（一次直接 SIGTRAP 在 `Data.subdata(in:)`）⇒ 现在统一先转 `[UInt8]` 再切，`ciphertext||tag` 与 nonce 的组合走 `SealedBox(combined:)`。

**M1 已完成**（2026-12-08）：`Sources/KeylandCore/SSH.swift`（openssh-key-v1 离线解析）+ CLI `add --kind ssh_key` 校验/自动指纹、`export ssh`、`verify ssh`。测试 32 例全绿（新增 `SSHTests` 9 例）。

M1 验收（真跑过）：

| §11 的验收项 | 结果 |
|---|---|
| `ssh-keygen -y` 推出的公钥指纹 == `public_hint` | ✅ 单元里让 OpenSSH 自己算并比对；CLI `verify ssh` 三方对账（库里记的 / 库里字节推的 / OpenSSH 算的）全等 |
| 导出文件 mode 精确 0600 | ✅ `open(..., 0600)` + `fchmod`，`stat` 实测 600；已存在时 `O_EXCL` 拒绝覆盖（rc=2），`--force` 才覆盖 |
| `ssh-add --apple-use-keychain` 可用 | ✅ 独立 `ssh-agent` 里 `ssh-add -l` 列出同一指纹 |
| 对真实 sshd `ssh -T` 成功 | ✅ OrbStack 起 `alpine:3.20 + openssh`（127.0.0.1:2222，`PermitRootLogin prohibit-password`，`PasswordAuthentication no`），拿 **keyland 导出的私钥** `ssh root@127.0.0.1` → `SSHD_AUTH_OK uid=0`；再把私钥文件挪走、只留 agent → `AGENT_ONLY_OK` |
| 库里无私钥明文 | ✅ `grep -c` 对 `vault.db`/`-wal`/`-shm` 全部 0 命中 |

解析层的取舍（重要，别当成 bug）：`openssh-key-v1` 的公钥 blob 是明文存放的，所以**带口令的 key 也能离线算指纹**（实测 `bcrypt/aes256-ctr` 那把照样出指纹），不需要临时明文落盘。老式 PEM（`BEGIN RSA PRIVATE KEY`）没有这个性质 ⇒ 只登记类型不登记指纹，CLI 打警告，要靠 `verify ssh --pub` 补。截断的 openssh key 在 `add` 时就被拒（私钥段声明长度与剩余字节必须吻合）。

未做（有意）：解 ssh 口令（M3 的 agent 才需要）、把 passphrase 单独存字段、`ssh-agent` 协议。

**M2 已完成**（2026-12-08）：`Bearer`（JWT 形状凭据）、`JSON`/`HTTP`（手写序列化与解析）、`Agent`（路由）、`Listener`（POSIX loopback + UDS）、`LaunchAgent`（开机自启），CLI 加 `serve`/`url`/`token`/`agent install|uninstall|status`，条目加 `environment` 维度。测试 49 例全绿（新增 `APITests` 9 + `HTTPTests` 8）。

M2 验收（真跑过，官方 CLI 0.45.19 直连 `127.0.0.1:18080`）：

| 项 | 结果 |
|---|---|
| `secrets-manager run … -- printenv GITHUB_TOKEN` | ✅ 打出库里的 `ghp_real_12345` |
| `secrets-manager secrets export --format=json/dotenv` | ✅ stdout 与写文件都对；`DB_URL='postgres://root@h:5432/db'` 说明 `{USER}` 插值通了，`LITERAL='literal {USER} here'` 说明 `{{USER}}` 转义通了 |
| 环境隔离 | ✅ `--env=prod` 只给 `prod-only` 那条，dev 的同名条目不串 |
| `login status` | ✅ `✓ Authenticated as machine identity`、`Token expiration: 3649d 23h`（claims 里的 `exp` 真被读到） |
| `login --method=universal-auth` | ✅ `--plain` 原样打回我们的 bearer |
| `projects get` / `environments get` | ✅ 表格出 slug/id，环境出 `dev`+`prod` |
| 认证边界 | ✅ 无 token → 401 `{statusCode,error,message}`（CLI 打印我们的 message）；TCP 上 `/v1/items`、`/v1/reveal`、`POST /api/v3/secrets/raw/*` 全 404；UDS 免 bearer 能 reveal |
| 单实例 | ✅ 同数据目录第二个 `serve` 被 `flock` 拒 |
| launchd 全周期 | ✅ `agent install` → `launchctl print` `state = running`、随机端口 `/v1/health` 有响应、UDS 能解自己库里的值、`plutil -lint` OK；`uninstall` → 进程被收走、socket 与 port 文件都清掉 |
| 明文与留痕 | ✅ 走完 HTTP 读之后 `vault.db`/`-wal`/`-shm` 里 `grep -c` 仍为 0；审计每笔 `reveal` 带 `env=` |

修掉的六个真 bug（都会咬人，别退回）：
1. `DispatchSource` 信号源没被住 → 出作用域就释放，处置退回 `SIG_IGN`，**`kill -TERM` 与 launchd bootout 都弄不死 agent**（实测 bootout 之后它还在正常服务）。现在 source 由 `AgentService` 持有，`handleSignals()` 统一装。
2. 信号处理队列用 `.main` 时事件排不到（主线程堵在 `run()` 里）；换私有队列后又出现收尾竞争：信号线程刚 `unlink` socket，主线程 `run()` 返回直接 exit，port 文件留下 ⇒ `stop()` 现在带锁且幂等，CLI 在 `run()` 之后再 `stop()` 一次，等它真清完。
3. `universal-auth/login` 原本挂在 bearer 校验之后 ⇒ 手里没 token 时永远走不到，等于废掉。现在它是 bearer 检查之前唯一放行的 POST，自己验 `clientSecret`。
4. `{X}` 插值的 `depth`/`stack` 是每次递归的局部变量 ⇒ `A={B}`、`B={A}` 会一路递归到爆栈。现在跨递归共享，绕圈与超过 8 层都留占位。
5. `{{X}}` 少打左花括号（输出 `X}` 而不是 `{X}`）——写测试断言时才暴露。
6. 请求头只在"没读到 `\r\n\r\n`"时才查大小上限 ⇒ 一个完整但超大的头照样收（32 KiB 上限形同虚设）。现在找到头尾也量一次。

CLI 侧事实纠正（0.45.19）：读命令在 `secrets-manager secrets` 组下；`export` 的 `-o/--output-file` 是**写文件的路径**，`--format` 才是格式；`run` 会自己丢掉名为 `USER` 的条目（`reserved secret name`），不是我们的 bug。

未做（有意）：兼容写端点（`compat=subset` 只有读）、UDS 面上的写操作（GUI 要的时候再加）、bearer 自校验（整串即凭据）。

**M3 已完成**（2026-12-09）：`SSHAgent.swift`（agent 协议编解码 + 消息机）、`SSHKeyring.swift`（身份从哪来：库 + unlock 锁存 + `ssh-add` 临时的）、`SSH.swift` 补 openssh bcrypt-PBE 解密与"从 32 B seed 补全密钥对"、`Listener.swift` 加 `serveSSH`（`ssh.sock`），CLI 加 `ssh-sock`/`unlock`/`lock`，`status` 出 ssh 表（谁能签、为什么不能签）。测试 **96 例全绿**（M2 结束时 49）：新增 `SSHAgentTests`、`SSHAgentSocketTests`、`SSHKeyringTests`、`SSHDecryptTests`、`LaunchAgentTests`、`PathUtilTests`、`KeychainScopeTests`。

M3 验收（真跑过。OrbStack 里 `alpine + openssh` 的 sshd 听 `127.0.0.1:2222`，`PermitRootLogin prohibit-password`、`PasswordAuthentication no`，容器里只放公钥）：

| §11 的验收项 | 结果 |
|---|---|
| ssh 经自研 agent 认证成功 | ✅ `SSH_AUTH_SOCK=$(keyland ssh-sock) ssh -p 2222 root@127.0.0.1` → `AGENT_AUTH_OK / root / Linux`；整条连接 0.09 s（bcrypt 在 unlock 时就跑完了） |
| `~/.ssh` 无私钥落盘 | ✅ 全程只有容器侧的 `authorized_keys`；`ls ~/.ssh` 里找不到本次任何 key（`keyland` 从没往那儿写过） |
| `audit` 有每次签名 | ✅ `ssh-agent agent_sign … fp=SHA256:… data=228B`，另有 `agent_unlock`/`agent_lock`/`agent_add`；权限不够时 `agent_denied`（带"库里有条目但签不了"或"口令没解"原因，但仍回 `AGENT_FAILURE`，不告诉对面库的形状） |
| 真 OpenSSH 客户端的其余用法 | ✅ `ssh-add -l`/`-L` 列出我们的身份与 comment；`ssh-add <库里已有的 key>` 不产生重复身份；`ssh-add <库外 key>` 进临时表（`keyland status` 打"另有 1 条"）、`-d` 撤掉、`-D` 只清临时不动库 |
| 带口令的 key | ✅ 锁着时 `Permission denied`；`keyland unlock` 后 `PWKEY_AUTH_OK`；`keyland lock` 之后又 `Permission denied` |

修掉的六个真 bug（都会咬人，别退回）：

1. **应答漏了分帧长度头**：`serveSSH` 直接把 payload 写回 socket，真客户端 `ssh-add -l` 立刻 `error fetching identities: invalid format`，agent 日志还在喊"帧超过 262144 B"（客户端把裸 payload 的头 4 字节当长度，之后我们读到它吐回来的垃圾）。加 `SSHFrame.wrap`；并补 `SSHAgentSocketTests`——真 socket 上裸客户端往返，单元层直接喂 payload 是看不见这层的。
2. **换 `KEYLAND_HOME` 不再共用主密钥**：KEK/bearer 以前在钥匙串里是固定账号 `kek`/`bearer`，第二个库 `init` 会悄悄拿到第一个库的 KEK。现在账号带规范路径（`KeychainScope`+`PathUtil`）。注意 `URL.resolvingSymlinksInPath()` 对**还不存在**的目录什么都不做，`/tmp/x` 与 `/private/tmp/x` 会算成两个账号（同一个库两把 KEK）⇒ 得自己 realpath 最近的已存在祖先再把缺的那截接回去。
3. **`agent install` 把相对路径写进 plist**：`./.build/debug/keyland` 装的时候能执行，launchd 的 cwd 是 `/`，于是永远起不来——`state = spawn scheduled`、`agent.log` 空白、什么错都不报。现在装的时候就变绝对路径，并要求是**普通文件**（目录也能过 `access(X_OK)`）。M2 那次"launchd 全周期 ✅"是用绝对路径调用装的，正好绕过这个洞。
4. **多余位置参数被静悄悄忽略**：`keyland add ssh X` 会存出一个名叫 `ssh` 的条目。管钥匙的 CLI 不该猜，现在直接报错退出。
5. **CLI 顶层不接错误**：任何 `throw` 都变成 `Fatal error: Error raised at top level` + 栈回溯（重名 `add` 就中招），脚本没法分辨失败原因。子命令挪进 `dispatch()`，顶层统一 `fail("\(error)")`，退出码 2。
6. `unlock`/`lock` 的位置参数索引错了一位（`args.positional` 里已经不含命令名），永远报"缺 --name"。

顺带：`addEphemeral` 先 `refresh()`，否则看不见库里已有的条目，`ssh-add` 同一把 key 会出现两条一模一样的身份。

**发布准备（2026-12-10）**：写用户向文档（`README.md`、`docs/getting-started|cli|ssh-agent|infisical-compat|security-model|roadmap.md`、`SECURITY.md`、`CONTRIBUTING.md`）时定了条规矩：**文档里每条命令、每段输出都必须是实跑的**。于是把默认数据目录、launchd、官方 CLI 三条路全跑了一遍，抓到四条真的：

1. `keyland status` 在**没建库的目录上会把库建出来**（构造 `Vault` 就 migrate 建表 + WAL），而那行"（未建库）"的判定取在 open 之后 ⇒ 永远打印"已建库"。现在先判断再打印，未建库只报目录与 KEK 去处并 `rc=2`，`openVault()` 里给 status 开的豁免一并删掉（不再需要）。
2. `url --print-env` 先打一行裸 URL，`eval "$(keyland url --print-env)"` 会把 URL 当命令执行（zsh：`http://127.0.0.1:18080 is a virtual file`），而 help 里写着"能直接 eval"。改成只打 `export` 行；"agent 没在跑/是残骸"两种情况从 stdout 提示改成 stderr + 退出码 2。
3. `--expires 2027-03-01` 按 UTC 解析、按本地显示 ⇒ `ls` 打 `2027-03-01 08:00:00`（东八区），看着像差一天。改成按本机时区解析（用户写日期想的是自己那儿的零点）。
4. 兼容层只认 `/api/v1/projects/<id|slug>`，而新版 CLI 的 `projects get <slug>` 打 `/api/v1/projects/slug/<slug>` ⇒ `Project "work" doesn't exist`。三种寻址都认了，`testProjectDetailsAndIdentities` 补断言（总数仍 **96 例全绿**）。

两条上游事实补档：`INFISICAL_URL_NO_UPDATE` 对 `secrets-manager projects|environments …` 不生效，会退回 CLI 配置文件里的域名（实测打到上次 spike 的 18080）⇒ 文档要求每条命令显式 `--domain`；`--projectId` 在新版已标 deprecated，推荐 `projects get <slug>`。

审计现状核实：bearer 缺失/错误的 `401` 只有 `agent.log` 一行（`tcp GET /api/v4/secrets → 401 (bearer)`），**不进 `audit` 表**；这条连同 `agent.log` 轮转一起进了 M4。文档另有两处诚实修正：项目不存在时兼容层回的 `error` 码是 `SecretPathNotFound`（严格说不对，CLI 不看该字段）；`docs/security-model.md` 明确写了"防文件外流，不防同 uid 进程"。

**M4-1 已完成**（2026-12-11）：`Backup.swift`（`.klb` 容器：38 字节明文头 + AES-256-GCM、`BackupStore` 负责本地/云端两份落点与保留策略）、`BackupTests`（23 例）、CLI 加 `backup` / `restore`。测试总数 **119 例全绿**（74.9 s）。

**M4-2 已完成**（2026-12-11）：恢复口令托管（`Recovery.swift`，§4 已记）。备份派生出口令就顺手写进钥匙串 `com.keyland.recovery`，`restore` 取值顺序 = 显式输入 > 托管条目 > 交互问，并且会说明用了谁；`keyland recovery [ls|show NAME|rm NAME]` 查看与删除；`--no-keychain` / `--icloud-sync` 两端可控。顺手补上 `restore` 一直漏记的审计行（`key=stored:NAME|provided|kek`）并新增 `recovery` 动作。测试总数 **126 例全绿**（75.4 s，新增 `RecoveryTests` 7 例）。

定下来的几件事：

1. **整个 38 字节明文头做 AAD**，不是只盖密文。`kdf`、`rounds`、`salt`、`version` 里任何一个被动过都必须认证失败——否则会出现"把轮数改小照样解得开"的静默降级，那是密钥工具最不该有的失败模式。
2. **头解析必须能单独跑**（`Backup.inspect` / `Backup.parameters(of:)`）。恢复前得先知道 `kdf`/`rounds`/`salt` 才能派生密钥，所以"读头"和"解容器"是两步；第一版把解析写在 `open()` 里，抽出来之后 `restore` 的错误路径才能分句说话。
3. **两种密钥来源分工明确，不互相冒充**。`kdf=1` 口令（PBKDF2-HMAC-SHA512 60 万轮、随机 salt）能跨机，代价是口令强度就是全部边界，所以策略硬编码：少于 20 字符、首尾带空白、中间夹换行一律拒，**没有绕过开关**。`kdf=2` HKDF(本机 KEK) 不要口令，但 KEK 在钥匙串里的账号是 `kek@<数据目录规范路径>`（按目录分区是有意的），所以换机器、换 `KEYLAND_HOME` 都解不开——它只配当同机安全网，文档里就这么写。
4. **口令一律不进 `argv`**：`--stdin` / `--passphrase-from-file` / `--passphrase-from-env` / 交互回退，`ps` 里不该躺着口令。`--gen-passphrase` 的口令只打一次。
5. **恢复是两遍**。第一遍全量校验（库结构版本、项目/环境名合法、`kind` 认识、base64 可解、`ssh_key` 还得能解析且与 `public_hint` 指纹一致），第二遍才写；`--merge` 撞名不覆盖、记冲突，`--replace` 必须 `--yes`，两种模式动手前都先写一份 `pre-restore-*.klb`（`kdf=2`，真验过它解得开）。`--dry-run` 连 pre-restore 都不写，这样"库没动"是真的没动。
6. `Backup.saltSize` / `keySize` / `headerSize` 提到 `public`——它们是格式的一部分，CLI 在另一个模块，拼错误信息要用。`maxPositional` 给 `backup` 记 0，多余位置参数必须报错而不是被吞。

已知限制（写进 `docs/backup.md`）：`rotation_due_at` 随备份写出但恢复时落不回（`Vault.addItem` 不收这个字段，库里那列一直空着）；备份不含 `audit` 与 `item_history`；不压缩不增量；iCloud 那份是普通拷贝，靠容器里的口令撑强度，读回要先 `startDownloadingUbiquitousItem` 再轮询（macOS 27 上被"优化存储"腾掉的文件是占位，直接解会撞认证失败）。

**M4 收尾（2026-12-12）**：菜单栏 UI（`MenuModel.swift` + `MenuBar.swift` + `ui run|dump|smoke`）与定期 job（`Jobs.swift` + `jobs ls|run` + `serve/ui run` 里的 30 秒 tick）。测试 **142 例全绿**（75.4 s，新增 `MenuModelTests`、`JobsTests` 等）。

实测过的：`ui dump` 的列表/搜索/到期与菜单同源；`ui smoke --open` 里搜索框真拿到键盘焦点、`--query` 过滤后只剩匹配行；点一行 ⇒ `pbpaste` 就是值、`audit` 里 `actor=menu`、`--copy-ttl 2` 到点剪贴板被清而 `--copy-ttl 0` 不清；`jobs run` 打出的排期是 `+6 h` / `+7 d`、同一刻再跑就是"没有到点的 job"；`serve --tick 2` 起 6 秒内两类 job 各跑一次、`kill -TERM` 干净收摊。

踩到的坑（四条都是"看着是 A 其实是 B"）：

1. **菜单弹开之后 GCD 主队列不泵**。`performClick` 进的是 `NSEventTrackingRunLoopMode` 的模态事件跟踪，`DispatchQueue.main.async`/`asyncAfter` 在那段时间里根本不跑：`menuWillOpen` 里靠 async 把焦点给搜索框的那一下从来没生效（`ui smoke` 一开始报的是假的 `false`，因为探针自己也没跑）。凡是"菜单开着时还要做事"都得挂 `RunLoop` 的 `.common` 模式（`MenuBarController.delay(_:body:)`）。
2. **搜索框拿到焦点时，`window.firstResponder` 是 field editor**（一块 `NSTextView`），不是那个 `NSSearchField`；判焦点要跟 `search.currentEditor()` 比。
3. **`NSApp.terminate` 对从终端裸起的进程不一定管用**：退出走的是 AppleEvent，没有 bundle / 没在 LaunchServices 注册的进程收不到，于是 `run()` 不返回、进程赖着不走（`NSApp.stop` 也没让它返回）。现在 `terminate()` = `cancelTracking()` + `terminate` + 一个 common 模式 timer 兜底 `exit(0)`，菜单里的「退出」和 `ui smoke` 共用这一条路。
4. **`screencapture` 在没有"屏幕录制"授权时不报错，只给你一张全黑的图**（同一台机器两次抓图像素级相同 = 画面根本没进去）。所以渲染层的验收不能只靠截图：结构靠 `ui smoke --print-menu` 打文本，行为靠剪贴板与审计，截图只当锦上添花。
5. 顺手记一条设计回退：`--click` 原来隐含"把菜单弹开"，于是 harness 一点就卡在模态里出不来。现在 `--click` 只触发那一行的动作（不开菜单也能点，`performActionForItem` 不要求可见），弹菜单是 `--open` 的事。

**M4 边角（2026-12-12）**：`AuthLog.swift`（兼容面的 401 进 `auth_log` 表，`keyland audit` 里看得见"谁敲门没敲开"，不带 bearer 也不带失败原因的原文）与 `AgentLog.swift`（`agent.log` 按大小轮转，`--log-file` 那条路径不再无限长大）。审计表从此有三类来源：本机动作（`audit`）、网络认证失败（`auth_log`）、SSH 签名（`audit` + `agent.log`）。

**M5-2（2026-12-13）**：MCP 服务（见 §6.3）+ `skills/keyland/SKILL.md`（只有 shell 的 agent 用的那份说明书）。测试 21 例（`MCPTests`），盯的是发现不了的错：各种响应里搜不到明文、`item_get` 默认拒且不写 `reveal` 审计、开关打开后审计是 `mcp:claude`、通知不回话、"没有这个工具"是 `-32602` 而工具失败是 `isError`。端到端真跑过：真进程 stdin→stdout 六问六答（通知那轮 stdout 不出声）、stderr 只有两行日志、`--allow-reveal` 开与关的取文明文对照、`mcp --print-config` 的 `command` 是绝对路径且带上 `KEYLAND_HOME`。

踩到的一条：`readLine` 只有 `strippingNewline:` 参数，没有 `separator:`/`encoding:`（想当然写了 stdio 分行的签名，编译期就炸，省了一次运行时调查）。

**M6-1 打包（2026-12-13）**：`Scripts/build-app.sh` + `Scripts/make-icon.swift` 出 `dist/Keyland.app`（`com.keyland.app`、`LSUIElement`、图标、ad-hoc 签名、`lsregister`，`--install` 进 `/Applications`，`--identity` 留给 Developer ID）。入口那条是新增行为：**bundle 里零参数 = `ui run`**（LaunchServices 双击不传子命令，裸二进制里"没参数"是打帮助，bundle 里什么都不做会被当成程序坏了）；`note()` 在 bundle 里额外走一次 `NSLog`（双击起来的进程 stderr 是 /dev/null），`out()` 故意不加 —— 那是数据通道，里面可能就是明文。

实测：零参数起 bundle ⇒ 三条监听 + 菜单栏活了、`job` 排了两项、`--tick` 到点真的跑了解析（日志里「到期扫描：1 条要留意」且**没有**「没有 bundle id」那句 ⇒ 走的是 `UNUserNotificationCenter`）；SIGTERM 之后 port 文件清掉、进程干净退出；`ui notify` 在终端那份上直接拒绝并给出正确解释，在 bundle 里报出 `com.keyland.app` + 授权状态。唯一没法自动化的是那个授权框 —— 系统级弹窗，只能人点（这台机器上第一次因未注册被系统代拒，所以 `ui notify` 现在报"用户关了"，去 系统设置 › 通知 › keyland 打开即可）。

**M6-1 之后补的一条（2026-12-13）**：用户实测「打包了、也跑了，就是没见过提醒」——原因是第一次那个授权框没弹（bundle 未注册被系统代拒），系统把决定记成"关"，之后 `add()` 只是被静默丢掉：代码全对、日志全干净、用户什么都没收到，正是 §6.2 禁止的那种静默。补了两处：菜单栏一行**通知检测**（`CenterNotifier.line`，四种状态分开写，`menuWillOpen` 每次刷；踩到 `populate` 早于预问回话 ⇒ 回话变了必须重画同一个 `NSMenu`，否则那行永远进不去）与 `deliver` 在授权没到位时把"本来要发：…"打进日志（launchd 下落在 `agent.log`）。`ui notify` 与菜单共用同一份文案源，`ui smoke --print-menu` 现在等状态回话再 dump。

实测：真 bundle（已授权）`ui smoke --print-menu` 打出 `通知：允许（横幅｜声音 开）`；换了个没问过的 bundle id 时 `ui notify` 报「没问过用户」并且 `CenterNotifier()` 初始化时的 `requestAuthorization` 失败会 NSLog 出来。`/tmp` 里放 bundle 跑不动（`sandbox_extension_issue_file_to_process … Operation not permitted`），验证得把 bundle 放自己家里。

**M7 插件钩子（2026-12-13）**：`install` / `health` 两个钩子，协议是 stdin 请求 JSON / stdout 响应 JSON（`docs/plugins.md`）。三条边界写死在 `Plugins.swift` 头上：明文只在人显式点头（`--with-value`）时递出去，**定期 job 永远不递**（`needs_value` 的 health 钩子在自动路径上跳过并 warn 出"要手跑"）；钩子超时杀（默认 20s）+ 输出 1 MiB 封顶 + 退出码带着 stderr 尾巴报错；插件目录与脚本形态当场验（属主 / 可写位 / 可执行位 / 不越目录 —— 不是沙箱，是把"装错了"变成一行报错）。默认步骤 = 说去哪儿（`TokenIssuer.urls`）+ 要人贴；贴回来走 `keyland set`（`Vault.update` 顺带把 `public_hint` 一起换，不然提示字段还是旧值的头尾 —— `rotate` 也一起修了）。健康检查搭 `expiry-scan` 那趟车（到期检测本身就是第一个健康检查），通知去重键带 detail，detail 变了再提醒。测试 16 例真跑 `/bin/sh` 子进程不 mock —— 协议长在 stdin/stdout 上，mock 掉等于没测。

**M8 多设备同步（2026-12-13）**：`keyland sync push/pull/status`。模型定的是**以备份为单位**（`Sync.swift` 头上写了为什么 SQLite 不能搬）：push 出 `.klb` 拷 iCloud 的 `keyland/`，pull 云端最新那份 merge —— 新条目写入、同名同值跳过、值不同记冲突且**本地赢**。同一条两边都改过就人来看冲突，要以对方为准走 `restore --replace`（有 pre-restore 兜底）：不做自动冲突解决，那是个假承诺。push 手动跑（口令 / KEK 没人给定时器）。实测：真 iCloud Drive 上 A 推 B 拉（两把不同 KEK、口令派生），B 库里拿到条目与提示字段；同一秒两次 push 分不出新旧（文件名就 1 秒粒度），测试里等过那一秒，真实场景里靠 `status` 认。顺手堵了个洞：`BackupStore` 加 `cloudRoot` 口子 —— 测试以前直接 `prune(keepCloud:)`，跑一次单测就可能清掉用户云端的真备份（`BackupTests` 那两处已钉到临时目录）。

**M9 SSH 钥匙的分发出口（2026-12-13）**：`install ssh --target`（公钥整行 `grep -qxF` 去重装进目标机 authorized_keys；远端命令由 `SSHInstall.remoteScript` 拼，公钥行单引号包住、comment 里的引号按 shell 规矩拆开 —— 不转义就是远端命令注入，测试钉死）、`export ssh --dest` 认目录且跟一份 `.pub`（0644，进程 umask 0077 要显式 fchmod）、`export ssh --icloud` 只放公钥进 iCloud Drive 的 `keyland/ssh/`、菜单栏 ssh_key 行的 ⌥ 备选「分享…」（公钥文本随便走；私钥两步确认、只分享导出的临时文件，60 秒后删）。**Apple 的 iCloud 钥匙串 SSH 通道第三方进不去**（`com.apple.ssh.passphrases` 是受限 access group；"Passwords 的 SSH Keys"这个特性不存在 —— 调研实证见 `docs/ssh-agent.md`）。**自有 access group 那条不做**（同日定）：导出到 iCloud + 加密库进 iCloud（`sync`）+ 口令进钥匙串（`com.keyland.recovery`，`--icloud-sync` 还能随 iCloud 钥匙串走）已经覆盖需求。

**M10 发版形状收敛 + 开关 + 更新监测（2026-12-13）**：release 只出一个 `.app`（CLI = app 里那份二进制，`keyland link` 软链到 PATH）—— 两个产物差不多大，一个就够了。两个开关存库 meta（`ui:menubar`、`cloud`，缺省开、老库不迁移）：菜单栏关了 `ui run` 就当 serve 跑（一个 app 两种用法），云关了 sync / backup --cloud / export --icloud 全只落本地。更新监测问 GitHub 公开 releases（`UpdateCheck`：Semver 比较 + **稳定版不追 prerelease**），`update-check` job 每天一次、有新版才通知（去重键带 tag）、菜单多一行点开发布页；断网只留 last_error 不骚扰。iOS 方向用户定调：**列表 + 复制到剪贴板**就是全部交互（给 moshi/Shellfish 那类应用导入），不做重机制。

**M10 补（2026-12-14）**：用户实测「下载 app 装了没反应」—— 根因是 §6.2 那类静默的 Finder 版本：双击起来没建库时 `fail()` 把「先跑 keyland init」写进 stderr 就退出，而 **Finder 双击的 stderr 是 `/dev/null`**，于是看起来就是什么都没发生。修法：`finderLaunch`（bundle 里零参数 + stderr 非 tty）这条路上的失败一律弹 `NSAlert`；第一次跑没建库直接给「现在建库并继续」按钮（走的就是 `keyland init` 三步）。注意判定用 `isatty(STDERR_FILENO) == 0` —— `isatty` 返回 Int32，`!isatty(...)` 编译都过不了。实拍验证：弹窗正常（标题/说明/两钮），终端跑同一二进制照旧只走 stderr 不弹窗（自动化不被卡）。

**M11 造 key + 管理页 + 自更新（2026-12-14）**：用户三连问（"搜索框不对"、"菜单要能管理，连创建 ssh 都没有"、"自动升级没有吗"）落成：① `SSHKey.generateEd25519` 自产 openssh-key-v1（零落盘；`ssh-keygen -y/-lf` 对拍为准，注意 `-y` **带 comment** 输出）；`add --kind ssh_key` 不给值就现造，`export public` 公钥行到 stdout。② agent TCP 面开管理口子：`/manage` 内嵌 HTML（匿名壳，token 走 URL fragment、只活 sessionStorage）+ `POST /api/v1/ssh-keys|tokens`、`POST /api/v1/ssh-keys/public`、`DELETE /api/v1/keys`，全卡 bearer —— **值的出口只有 token 创建那一次**，存量明文照旧只走 UDS/菜单/CLI（§6 的线没退）。菜单加「新建 SSH 密键…」「管理页面…」。③ 自更新 `Update.install`：下 zip → 对 `SHA256SUMS` → 原子换包（`.old-<ts>` 兜回滚，删旧包交给延后的 shell）→ `open` 重启；`update-auto` 缺省开，每天的 update-check 就地装（装完 `exit(0)`，launchd KeepAlive 拿新包再起）。④ 搜索框宽度按最宽行实测（`fitSearchWidth`）—— 固定 240pt 在宽菜单里只占半截，就是用户说"框不对"的真相。坑族再见：`boundPort` 是 UInt16 非 Optional，`guard let` 编译都过不了。

**M12 网页为主界面 + 类型选择 + 装进 ~/.ssh（2026-12-14）**：用户定调"搞个网页就是因为走命令麻烦，网页上这种也是需要能调整"——管理页升级为**主界面**：造 ssh key 可选类型（ed25519 / ecdsa-p256 / rsa-2048|3072|4096）与项目/环境，造完或存量都能一键**装进 ~/.ssh**（0600 + `.pub` 0644，重名拒绝、force 才覆盖）。生成器三种类型全部 `ssh-keygen -y/-lf` 对拍（RSA 材料从 SecKey 的 PKCS#1 DER 挖，mpint 顺序 n,e,d,iqmp,p,q；ECDSA 私钥段 curve 名 + Q + mpint d）；curl 实测 RSA-2048 造→装→`ssh-keygen -y` 认。菜单造 key 弹窗加「写进 ~/.ssh」钮。注意 keyland 的 ssh agent 仍只签 ed25519（§7）——别的类型走文件用。同轮：`keyland link` 不带参数 = 自动挑目录（/usr/local/bin → ~/.local/bin + ~/.zshrc 幂等补行），app 起来自动链（CLIPath），用户原话"系统没有 keyland 这个 command"就是缺这一步。发布事故一则：v0.3.3 的 GitHub Actions macos-arm64 runner 排队超时（"job was not acquired"），非代码问题，0.3.4 顶上。

**M13 生成方案插件化 + 过期 + 剪贴板兜底（2026-12-14）**：用户点名 token 侧三处硬伤："随机生成这个也不对，正常是可以选择生成方案的""过期时间这些也都没有""网页上会报错无法写入剪贴板"，且定调"生成方案应该就是走 plugin 实现"。落成：① 插件新增 `generate` 钩子（manifest 的 `hooks` 认 `install|health|generate`，脚本回 `{"value":"…"}`，`formats` 声明管哪些方案）；`SchemeGen` 做解析 —— **内置能造的优先，插件兜底自定义方案**（内置同名插件抢不过），`GET /api/v1/formats` 给页面下拉。② 造 token/ssh 都收 `expires`（YYYY-MM-DD → Util.parseLocalDate）进 `expiresAt`。③ 页面剪贴板三层兜底：clipboard API → execCommand → **值显示在可选中的框里手选**（值丢失不可接受；报错只许在最后一步）。④ 项目/环境收进"位置"折叠（默认 default/dev）—— 用户对默认项目的困惑照旧在文档里答。坑：插件脚本是直接 exec 的，测试里的小脚本没 shebang 会 `exec format error`；`hex32` 是 32 **字节**（64 个 hex 字符）。

**M14 插件市场（Claude Code 模式）+ 装机/自动更新（2026-12-15）**：用户两件事：仓库转到 `keyland-secret-manager` org（全部默认 URL / remote 迁移，GitHub 对旧地址自动跳转）；插件要**有地方装**，且市场照 Claude Code 的 marketplace 模式 —— 市场 = GitHub 仓库 + `.claude-plugin/marketplace.json`（兼容根 `marketplace.json`），`source` 认三种：市场仓库内相对路径、`github:owner/repo[/path]`（或 `{"github":…}`）、URL（目录基址/zip）；`npm:`/`git+` **明说不支持**。落成：`Market.swift`（清单存库 meta `plugin:markets`，缺省官方市场垫底不给删；`marketplace add owner/repo` 先验拉得到再收）；`PluginInstaller` 装机记录 `keyland-install.json`（来源/市场/内容哈希）+ 回源 `update`（哈希变了才换，手动放的只报不动）；API 七口（plugins 列/装/更/删 + marketplace 列/加/删）；页面插件区 + 市场区（安装/卸载/检查更新/添加市场/从源装）；CLI `plugin install|rm|update|init|marketplace|market`；模版 = `plugin init` 脚手架 + 市场里的 `hello-keyland` 活例子（三钩子全带）。官方市场那份 marketplace.json 也兼容 Claude Code —— 同一个仓库两边都能当市场用。坑：staging 目录名（copied/unzipped）撞 Plugins.load 的"名字=目录名"校验，外来安装一律先按 manifest 名改名再验。

**M15 页面拆 tab + 公钥进 iCloud + 模版撤出市场（2026-12-15）**：用户三处纠偏："插件市场和管理都乱在一起了""hello-keyland 模板也需要能安装吗""页面本身应该是一个tab 插件是一个tab，能自定义地址就行""我要的公钥塞进icloud呢"。落成：① 页面拆两个 tab —— **管理**（条目列表/搜索/造 SSH/造 token/删）与**插件**（已装 + 市场）；市场就一个**可自定义地址**（owner/repo 或 URL，sessionStorage 记住当前选的），缺省官方市场。② hello-keyland 是**模版不是可装条目**：从 marketplace.json 的 plugins 里撤掉（留在仓库作活例子，`keyland plugin init NAME` 就地生成同款）——市场列表留给用户自己发的插件。③ **公钥进 iCloud** 补齐到页面/接口（早先只有 CLI 的 `export ssh --icloud`）：`SSHKey.installPublicToICloud` 写 `keyland/ssh/<name>.pub`（0644，公开材料）；安装接口拆 `dotssh`/`icloud` 两个开关，页面行加「公钥进 iCloud」钮 + 造 key 表单顺手勾选；云开关（`config cloud`）照旧把门。私钥永远不进同步盘的线没动。验证：curl 实测 iCloud 落点 0644、云关 400；页面 grep 出 tab 与按钮标记；全套 233+ 例绿。

**M16 托盘图标/反馈/ssh 二级菜单（2026-12-15）**：用户四点："图标比别的来说太小了""复制成功提示别放 tray 里，加个 notification 就行，现在会多个白点""ssh 点击应该是复制公钥 / 进管理页高亮 / 二级菜单（导入 ~/.ssh、公钥进 iCloud）""我做这个的初衷就是生成 sshkey 然后简单送给 moshi 这种手机客户端导入"。落成：① 图标 18pt → 22pt（SF Symbol 路径 15pt/semibold）。② 复制反馈从"图标上打 ✓"（白点的来源）改成**系统通知**（`CenterNotifier.available ? CenterNotifier() : PrintNotifier()`），图标不再动。③ ssh 行改**二级菜单**（⌥ 备选那套撤，功能全收进子项）：复制公钥 / 装进 ~/.ssh / 公钥进 iCloud / 复制私钥（慎）/**分享私钥文件（AirDrop 等）…** / 分享公钥… / 在管理页打开（`#item=` 深链，页面滚动高亮对应行）/ **删除…**（确认后 `vault.delete(actor:"menu")`）。④ 初衷对齐：「分享私钥文件」= 一确认走分享面板（0600 临时副本、60 秒后自清），AirDrop 直达 moshi/Shellfish 导入。坑：`boundPort` 是 UInt16 非 Optional 又绊一次（`guard let` 用两次了，下次先看类型）。

**M17 私钥收口：唯一去向 = ~/.ssh（2026-12-15）**：用户划红线："私钥只能安装到 ssh 文件夹！公钥才是可对外分享的！"。据此把 UI 上私钥的**其余出口全撤**：ssh 子菜单删掉「送到我的设备（AirDrop 私钥）…」与「复制私钥（慎）」，连 `confirmAndSharePrivate` 的临时文件分享机器一起删（clean cutover）—— 子菜单只剩：复制公钥 / 分享…（公钥）/ 装进 ~/.ssh / 公钥进 iCloud / 在管理页打开 / 删除…。规矩成文：**私钥出库只有"装进 ~/.ssh"一个动作**（CLI 的 `get`/`export ssh` 是留给自动化与应急的旁路，文档里一直写明）；分享面板只会出现公钥文本。之前"AirDrop 送 moshi"的方案作废 —— 手机导入的路以后走别的机制（比如配对/一次性通道），不走私钥分享。

**M18 重名处理：标准公私钥语义（2026-12-15）**：用户两锤定音："装进ssh是死钥！点击装进ssh就是私钥导入进去！然后要处理下重名问题！""都是标准的公私钥逻辑啊"。照标准语义收：**私钥 = 导入 `~/.ssh`（唯一出口），公钥 = 分享/分发**。`installToDotSSH` 重做为三态 `DotSSHOutcome`：`installed`（新装）/ `alreadyInstalled`（**同一把 = 幂等成功**，内容哈希一致不报错、顺手对齐 .pub）/ `conflict`（**另一把占名** → 带占位者指纹，不闷头拒也不闷头盖）。菜单统一入口 `doInstallToDotSSH`：冲突弹三选（覆盖 / 换名…（递归装新名）/ 取消）；API 409 带 `occupant`；页面 confirm 覆盖。副本识别升级：除按名查三个落点外**按内容哈希扫整个 `~/.ssh`** —— 换名装的副本删条目时也认得（不漏删、不误删）。

**M19 issue 轮：#1/#2/#3/#7 修复（2026-12-15）**：用户在仓库提了 7 个 issue，先修 bug 与文档四条。#1 jobs：失败从写死 `failed`（claim 只认 pending ⇒ 一次断网废一个 job）改成**回 pending + `run_at` 推后 5 分钟重试**，`ensureJobs` 顺手复活老库遗留的 failed 行（不插重复行）；旧契约测试 `testUnknownKindFailsAndWaitsInsteadOfLooping` 的 `.failed` 断言同步改 `.pending`。#2 管理页：行操作全部带 `project`（API 六处不再静默回退 default，缺了直接 400 带话）；深链改 `#tab=…&id=<条目 id>` 按 id 定位高亮（同名不同项目/环境不点错行，`#item=名字` 老链接兜底）。#3 菜单三处：「公钥进 iCloud」补云开关校验（和 API 同规矩）；`complain` 标题不再写死「复制失败」（改「没做成」）；`installUpdate` 的进度提示改非阻塞 `flash`（不再弹模态框挡着下载）。#7 文档：`ssh-agent.md`/`roadmap.md` 清掉 M17 已作废的私钥分享/⌥-分享/AirDrop 描述，明确私钥唯一出口 `~/.ssh`、对外只有公钥。剩 #6（页面四 Tab 重构）/#4（Token 生命周期）/#5（同步作用域 + 网页推拉）按序跟进。

**M20 issue 轮：#4/#5/#6 一把清（2026-12-15）**：三件大活一次出。① **Token 生命周期（#4）**：录入外部签发的 token（`POST /api/v1/tokens/import`，形状按生成方案校验，对不上 422 带话、`force` 才放行；页面有批量粘贴口子）、`PUT /api/v1/tokens` 改值（旧值进 `item_history`）、`PATCH /api/v1/keys/meta` 改提示/到期（显式 `null` 清）/作用域、`GET /api/v1/keys/history` 版本历史、续期向导走插件 `install` 钩子的 steps（kbd/url/prompt/command/line 网页渲染，完成动作 = 改值 + 刷到期/提示）；页面 Token Tab 带统计卡（总数/30 天内到期/已过期/仅本机）与到期、健康（插件 `health`/`expires` 钩子）、作用域三列。② **同步作用域（#5）**：`item.sync_scope`（schema v1→2，老库 ALTER 补列），push 只出「共享」条目（本地灾备仍全量）；`restore` 加 `prefer`，冲突逐条可选「云端赢」（报文带 `overwritten`）；网页同步 Tab：状态卡 + 推送抽屉（托管 KEK / 新生成口令回一次 / 手动输入，口令可托管进恢复口令库、可交 iCloud 钥匙串）+ 拉取先 dry-run、冲突逐条勾选再合并。③ **管理页四 Tab 重构（#6）**：密钥 / Token / 插件 / 同步 + 顶部栏（搜索、菜单栏开关、浏览器打开、版本与更新状态、设置抽屉：menuBar/cloud/updateAuto + 检查更新 + 通知授权状态）；alert/confirm/prompt 全撤，确认走 Modal、长结果与向导走 Drawer、反馈走 Toast；`replaceState` 读完 token 立刻清地址栏；非 ed25519 造 key 时当场警告（装 ~/.ssh 只认 ed25519）；列表内联编辑（提示/到期）。测试全绿 + 22 项 HTTP 冒烟全过（形状 422/force、批量、作用域 toggle、到期设/清、push 过滤、generate 口令回一次、dry-run 冲突、preferCloud 覆盖、改值进历史、四 Tab、replaceState）。

**M21 开机启动开关（2026-12-15）**：用户："还差个开机启动吧"。此前只有 CLI `keyland agent install`（launchd plist 跑 `serve`，bootstrap 即启动、会跟在跑的 agent 抢锁，纯后台场景用）。设置抽屉补「开机启动」开关：app 里走 `SMAppService.mainApp` 注册 **Keyland.app 本身**为登录项（系统设置 › 通用 › 登录项 里看得见、删得掉；注册不拉起、与在跑实例零冲突；`keyland link` 软链 CLI 也认得出 bundle），裸二进制回 `NoLoginItem` 指路 `agent install`。面：`LoginItemControlling` 协议（宿主注入，测试换假件）+ settings GET/PATCH `launchAtLogin`（没接登录项的宿主 501）。测试带假登录项走开关往返 + 501 边界。

**M22 开机启动升级为一等配置（2026-12-15）**：用户："开机是否启动应该是一个配置，开关，菜单栏也要有"。`Settings.launchAtLoginKey = ui:launch-at-login`（缺省**关**：装好不等于要开机自启；`Settings.describe` 加 `defaultOn:` 参数，`config ls` 如实写「关（默认）」）。单一动作口 `LoginItems.setLaunchAtLogin`（动作成功才写 meta）+ 显示状态 `launchAtLoginIsOn`（有真登录项看真状态 —— 系统设置里被删了如实显示关；没有才看库里的配置）。三处开关同一源：设置抽屉（PATCH）、**菜单栏「开机启动」勾选项**（`toggleLaunchAtLogin`，onWork 队列上读写）、CLI `keyland config launch-at-login on|off`。测试扩到 meta 持久（on/off）+ 无真登录项回落配置。

**M23 issue 轮修复 #9-#17（2026-12-16）**：九条 bug 一次清。**#9** `BackupItem.sync_scope`（`sync_scope` 字段，老备份 nil→恢复兜 `shared`）：snapshot 写、restore 带回 —— 仅本机条目恢复后不再变 shared 漏去 iCloud。**#10** 拉取抽屉有口令来源（托管 KEK / 手输口令）+ dry-run/合并两键；kdf 与口令模式对不上直接 400 说人话。**#11** 网页 push 云开关把门（`toCloud: Settings.isOn(cloudKey)`），status 回 `cloudEnabled`，页面开关不再恒亮。**#12** 导入冲突闭环：同名只跟 ssh_key 认，409 带 `conflict` 结构，页面「覆盖/换名/取消」三选（`force` 覆盖、`installForce` 装入）；`installToDotSSH` force 盖写前把旧私钥与 .pub 备份成 **0600 回滚副本**（`DotSSHOutcome.installed(path:backups:)`）。**#13** PUT tokens 先校验后写（坏 expires 400 且值/版本/历史不动）、只认 `.token`（同名 ssh_key 不许碰）+ id 定位。**#14** health 参数 body 优先 query 兜底，单条检查缺 project 400（issue #2 规矩）。**#15** 页面到期日改本地时区 `fmtDate`（`toISOString` UTC 东八区早一天、保存逐次提前）。**#16** NoLoginItem 也是"没接登录项"（协议加 `supported`）→ PATCH 501 指路；页面开关失败回弹。**#17** 托管口令条目名带备份文件名（每份备份各留一条，旧口令不覆盖）；`RecoveryStore.warning` 是提示不是拦路（旧码把它当不可用，托管从没真落过）—— 托管走 save、warning 并排带上。测试 +8（scope 往返/老备份兜底/原子性/body 参数/501/cloudEnabled/SSH 覆盖备份）+ 12 项 HTTP 冒烟全过。

**M24 操作指南上页面与菜单（2026-12-16）**：用户确认核心场景（"交换 sshkey 实现多个机器免密登录"）后要求补操作指南。页面顶栏加「？」拉帮助抽屉（核心场景五步：造 key → 本机免密 → `install ssh --target` 给对方免密 → iCloud/export 铺多机 → 手机/第三方只给公钥；铁规矩：私钥只去 ~/.ssh 或导出文件）+ `#help=1` 深链；菜单加「使用指南…」（openGuide）开页即拉抽屉。场景链路当日实测：生成 → `export public` → `export ssh --dest`（0600/0644）→ `--icloud` 公钥 → `install ssh --dry-run`（authorized_keys 整行去重）全通。
