# 安全模型

写的是**已经实现**的与它的边界，不是计划（计划见 [roadmap](roadmap.md)）。

## 一句话边界

keyland 防的是**文件外流**：库文件丢了、备份被拷走了、笔记本不在你手上了。它**不防**"这台机器已被同用户进程或 root 完全控制" —— 那种前提下 Apple 自己的钥匙串也救不了你（钥匙串 ACL 管应用，不管同 uid）。任何号称"防同 uid 恶意进程"的本地密钥管理器都在卖假东西，这里明说不装。

## 加密布局

- 每条值一把独立 DEK，**AES-256-GCM**，`AAD` 绑 `item_id + version`：跨行搬密文或版本对不上直接解密失败，不静默解出错的东西。
- 两层：DEK 由 KEK 包着存库（`wrapped_dek` + 两个 nonce）。
- **KEK** 32 B 随机数，存登录钥匙串（`com.keyland.kek`，账号 `kek@<数据目录规范路径>`，`AfterFirstUnlock`）—— 按目录分区是故意的：两个 `KEYLAND_HOME` 不共用主密钥。
- OpenSSH 私钥自带的 AES-CTR / bcrypt-PBKDF 是自己实现的（系统库不给），没引第三方。

## 文件与 socket

| 东西 | 位置与权限 |
|---|---|
| 数据目录 | `~/Library/Application Support/keyland`，`0700` |
| `vault.db` / `-wal` / `-shm` | `0600`（umask 0077） |
| `agent.sock` / `ssh.sock` / `port` / `agent.lock` | `0600`，UDS accept 后还校验对端 uid |
| KEK / bearer | 登录钥匙串，按数据目录分账号 |
| `agent.log` | `0600`，只有请求行，不写值（**明文文件，别同步上云**） |

## 三条面各自的凭据

| 面 | 凭据 | 说明 |
|---|---|---|
| TCP `127.0.0.1:<随机端口>` | bearer（恒定时间比较） | 只读；明文出口在这条面 404（连存在都不承认）。bearer 是 JWT 形状但签名段是随机数，claims 不可当输入 |
| UDS `agent.sock` | 文件权限 + uid 校验 | `reveal` 只在这条面上 |
| UDS `ssh.sock` | 同上 | OpenSSH agent 协议：**任何能连上的进程都能请它签名**（agent 模型固有）。缓解：只签 ed25519、带口令的 key 要 `unlock` 才列出、`lock` 随时收回、每次签名落审计 |

## 明文的生命周期

- 解密只在 agent 进程内，用完显式清零 —— **这是尽力而为**（`Data`/`String` 的临时拷贝不受控；强保证要自定义缓冲区，没做）。
- `keyland get` 进了管道/终端回滚/history 就不是 keyland 能管的范围。
- `export ssh` 落 `0600` 文件是**故意留的逃生口**（有些工具就要文件），写审计。
- **剪贴板**（菜单点一行）：值进系统剪贴板，同机进程都读得到。缓解三条：`org.nspasteboard.ConcealedType` 标记、默认 15 秒清、只在内容还是我们的时候清。"到点清"不是安全保证，那 15 秒里值是公开的。
- **通知**：正文只有名字、项目/环境、相对时间，**永远没有值**（通知中心别的 app 也看得见）。

## 审计

动作：`add / update / delete / reveal / export / verify / backup / restore / recovery / agent_sign / agent_add / agent_remove / agent_unlock / agent_lock`。`DETAIL` 只允许指纹、字节数、dest、条数、文件名、口令来源（`key=stored:NAME` / `key=provided` / `key=kek`）—— **任何情况下不出现明文值或口令**。认证失败（401）不进 `audit` 表，只在 `agent.log` 有一行。

## 备份（`.klb`）安全上的五件事

细节见 [backup](backup.md)：

- **口令就是唯一屏障**（PBKDF2-HMAC-SHA512 60 万轮 ≈ 单机每条 0.25 s，救不了短口令）⇒ CLI 硬拒 <20 字符的口令，没有绕过开关。
- **默认托管一份口令**在钥匙串（同机 restore 免输）——它不是后门（换机/`recovery rm` 就没了），但意味着**能读你登录钥匙串的进程能解开这台机器备份过的每一份 `.klb`**。不想要就 `--no-keychain`。
- 明文头 38 字节整块做 AAD：改 `kdf`/轮数/salt 都直接认证失败，没有"静默降级"这种最难查的失败。
- `--from-kek`（含 pre-restore）**不是备份的替代品**：换机/换目录解不开，定位是"同机反悔药"。
- **`.klb` 是新的明文等价物**：值不再"永不落盘"，`--cloud` 还会进 iCloud Drive。`--cloud-keep` 是安全参数不是磁盘参数。

另一面：**这正是抗"钥匙串被重置"的机制**。CDHash 一变或钥匙串被清，旧库永远解不开；口令那份 `.klb` 不依赖 KEK，是唯一救得回来的东西。

## 编译与签名（从源码构建必看）

- 未签名二进制的 Keychain ACL 认 CDHash：**重编译一次就变**，老条目不再被认 → SecurityAgent 弹窗**阻塞**（launchd 里表现为 `running` 但没 socket、`agent.log` 一个字不写）。
- 处置：`security delete-generic-password -s com.keyland.kek -a "kek@<数据目录>"`（bearer 同理）后重新 `init` —— **代价是旧库再也解不开**。所以拿到签名身份前，别把重要东西存在自己编的二进制里。
- 自动化/CI：固定签名身份，或显式用 `KEYLAND_INSECURE_KEK_FILE`（测试专用，每次调用打警告）。
- 正式发布走 Developer ID + notarization（bundle id 前缀 `com.keyland.*` 是占位）；沙盒暂不开，是之后的安全升级。

## 数据在哪（删干净要动几处）

```
~/Library/Application Support/keyland/              库、wal/shm、socket、port、lock、agent.log
~/Library/LaunchAgents/com.keyland.agent.plist      只有跑过 agent install 才有
钥匙串 com.keyland.kek  / kek@<数据目录>            主密钥
钥匙串 com.keyland.api  / bearer@<数据目录>         HTTP 面凭据
钥匙串 com.keyland.recovery / <名字>@<数据目录>     托管的备份口令（可选）
```
