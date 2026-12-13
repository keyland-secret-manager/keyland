# 备份与恢复（`.klb`）

`keyland backup` 把整个库加密成一个自洽的文件；`keyland restore` 先把里面每条都校验一遍，全对才动库。

## 备份

```console
$ keyland backup --gen-passphrase
备份 2 条 → …/backups/keyland-20261211T100214Z-9d65543b.klb(959 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令(只打这一次,抄进密码管理器):bw6vw5-AsD8SW-pG9gBx-Q4yvpH
本地留 14 份,这次清掉 1 份最旧的
```

- 口令四种给法：交互敲（不回显）、`--stdin`、`--passphrase-from-file`、`--passphrase-from-env`。**绝不进命令行参数**（`ps` 看得见）。
- 少于 20 字符、首尾带空白、夹换行的口令直接拒，没有绕过开关 —— 备份是能被拷走慢慢试的东西。
- `--out PATH` 写到指定文件（不参与 `backups/` 保留；已存在拒绝，`--force` 覆盖）；`--cloud` 把默认那份拷 iCloud Drive `keyland/`。

## 恢复

```console
$ keyland restore keyland-20261211T100155Z-9d65543b.klb --dry-run
试演(库没动):备份 2 条 → 写入 2,跳过 0,冲突 0
```

| | 行为 |
|---|---|
| 默认 `--merge` | 新条目写入；同值跳过；**不同值记冲突、库里原值不动**（绝不覆盖） |
| `--replace --yes` | 删光再按备份重建；没有 `--yes` 直接退出码 2 |
| 动手前 | 自动留 `pre-restore-*.klb`（KEK 派生，真能解开） |

恢复两遍：先把每条校验（库结构版本、项目/环境名、类型、base64、`ssh_key` 还得能解析且指纹一致），一条不过就中止。审计记 `restore`，`DETAIL` 只有口令来源（`key=stored:NAME` 这种）——口令本身永不进审计。

## 多设备同步

```console
$ keyland sync push --gen-passphrase --icloud-sync
push：2 条 → …/backups/keyland-….klb（本地留 14 份）
  云端：…/com~apple~CloudDocs/keyland/keyland-….klb（云端留 7 份）
$ keyland sync pull        # 另一台机器
pull：keyland-….klb（2 条）  写入 2，跳过 0，冲突 0
```

以**备份为单位**，不是"两边随便改"的实时同步：

- `push` 出 .klb 拷 iCloud Drive，**手动跑**（备份要口令，定时器拿不到）；`pull` 取云端最新那份 merge（新条目写入、同值跳过、**冲突本地赢**）。
- 两边都改过同一条 ⇒ 冲突列出来人来定；要以对方为准走 `restore --replace`。**不做自动冲突解决**。
- 跨机器必须口令派生（`--from-kek` 换机解不开）；`--icloud-sync` 让口令跟着 iCloud 钥匙串走，另一台 `pull` 不用抄。
- 不同步 `vault.db` 的原因：SQLite 经 iCloud 会被撕成两半（-wal/-shm、双写、"优化存储"腾成占位）；`.klb` 是写完就不动的快照。
- 文件名 1 秒粒度：同一秒两台都推了就分不出新旧，`status` 里挑，`--file` 指定。

## 口令放哪儿

托管 = **同机恢复不再问口令**（`--no-keychain` 关掉）：

- 位置：钥匙串 `com.keyland.recovery`，账号按数据目录分区；默认不进 iCloud，`--icloud-sync` 才加同步标记（端到端加密；能否落到新机器取决于 Apple ID 的钥匙串同步）。
- 取值顺序：**显式输入 > 本机托管 > 交互问**。用了托管会先说明（"用了本机托管的口令：NAME"），不悄悄用。
- `keyland recovery` 列表（不含口令）/ `show NAME`（打到 stdout）/ `rm NAME`，都进审计。
- 托管的口令是**明文**存在系统托管位置的，它不是第二份加密备份 —— 作用只是让人不用记口令。搬机器靠的是"口令 + `.klb`"这一对。

## 容器长什么样

| 偏移 | 长度 | 内容 |
|---|---|---|
| 0 | 4 | `KLB1` |
| 4 | 1 | 容器版本（现在 1） |
| 5 | 1 | 密钥来源：1=口令 PBKDF2，2=本机 KEK 的 HKDF |
| 6 | 4 | 轮数（大端）；来源 2 恒为 0 |
| 10 | 16 | salt；来源 2 是 16 个 0 |
| 26 | 12 | AES-GCM nonce |
| 38 | … | 密文 + 16 B 认证标签 |

**明文头 38 字节整块做 AAD**：改 `kdf`、改轮数、换 salt 都是认证失败，不会"悄悄换成弱派生解出垃圾"。明文是 JSON manifest（条目按 `project/env/kind/name` 排序，两份备份可直接 diff），装的是装机 id、库结构版本、备份时间、每条的值/类型/项目/环境/名字/指纹/到期 —— **不含审计与历史版本**（备份是为了救密钥，不是还原日志）。

## 两种密钥来源

| | 怎么派生 | 跨机 | 用在哪儿 |
|---|---|---|---|
| 口令 | PBKDF2-HMAC-SHA512 60 万轮，随机 salt | 能 | 真正的灾备/迁移；**口令就是唯一屏障** |
| `--from-kek` | HKDF-SHA256(本机 KEK) | **不能** | 同机安全网（pre-restore）。换机器、甚至换 `KEYLAND_HOME` 都解不开 —— KEK 的钥匙串账号按数据目录分区 |

## 什么时候解不开（诚实清单）

- 口令不对 / 文件被改过一个 bit（含头部任何字段）→ `解不开:口令不对,或者这个文件被改过(认证标签不匹配)`。**别拿它覆盖库**。
- 文件太短、开头不是 `KLB1`、容器版本比构建新 → 各有各的话。
- `--from-kek` 那份换机/换目录 → 认证失败（不是 bug）。
- 口令忘了：**没有**重置这条路，也没有绕过口令的副本。唯一例外是你自己托管过（只在本机有效）。不想留就 `--no-keychain`。

## 已知限制

- `rotation_due_at` 进备份但恢复落不回库（该列现在恒空）。
- 不压缩不增量：1 MiB 的值 ≈ 1.4 MiB base64 再加密。
- iCloud 那份只是拷贝（不走 CloudKit），强度就是容器里的口令；被"优化存储"腾掉的占位文件会先下载、最多等 30 s，等不到报错而不是解占位。
