# 当 OpenSSH 的 agent 用

`eval "$(keyland ssh-sock --print-env)"` 之后 `ssh` / `git` / IDE 直接连 `ssh.sock`：签名在 keyland 进程里做，私钥不写盘，`~/.ssh` 可以是空的。

## 支持到什么程度

| | |
|---|---|
| 协议 | OpenSSH agent 协议；`ssh-add -l` / `-L` / `-D` 都认 |
| 只签 | **ed25519**。RSA / ECDSA 存得进、导得出，但不列给 `ssh`（不列就不会被挑中，免得"看着能用、真用时报错"） |
| 带口令的私钥 | 默认不列出；`keyland unlock NAME [--ttl 秒]` 后才签，`keyland lock NAME` 随时收回 |
| 重复身份 | `ssh-add <库里已有的 key>` 不产生重复身份 |

## 真机验证过

服务端是容器里的 alpine + openssh（`127.0.0.1:2222`，只放公钥）：

| 场景 | 结果 |
|---|---|
| `SSH_AUTH_SOCK=… ssh -p 2222 root@127.0.0.1` | 认证成功，`~/.ssh` 里没有私钥 |
| launchd 起的 agent + 真钥匙串 KEK | 同上 |
| 带口令的 key，锁着 | `Permission denied (publickey)` |
| 带口令的 key，`unlock` 后 / `lock` 后 | 认证成功 / 又 `Permission denied` |

每次签名一行审计（`ssh-add -l` 只列身份不签名，不留签名行）。

## 钥匙怎么到别的机器 / 别的应用

| 要什么 | 走哪条 |
|---|---|
| 给服务器 / GitHub 授权 | `keyland install ssh --name X --target user@host`，或 `export ssh --name X --icloud`（公钥进 iCloud Drive） |
| 自己另一台机器用同一把私钥 | `keyland sync push` → 另一台 `sync pull`（加密容器） |
| 装进别的应用（1Password / Secretive 那类） | **不提供私钥导出**（M17：私钥唯一出口是 `~/.ssh`）。它们要的公钥走菜单「分享…」或 `export public`；私钥落盘仅 `export ssh --dest`（自动化/应急旁路） |
| 手机 SSH 应用（moshi / Shellfish） | 不提供私钥导出；复用它们自己的钥匙，或把**公钥**带过去（「分享…」/ iCloud 的 `keyland/ssh/`）。iOS 轻客户端路线见 [roadmap](roadmap.md) |

**Apple 自家的 iCloud 钥匙串 SSH 通道，第三方进不去**（2026-12 核实）：

- 系统 `ssh` 的钥匙串条目存的是**口令**不是私钥，在受限 access group `com.apple.ssh.passphrases` 里，只有 Apple 签名的 `ssh` 持有。
- "Passwords 应用里的 SSH Keys"不存在（Apple 支持文档 120758：只有密码 / passkey / 验证码 / Wi-Fi / 共享组）。
- 可行的系统机制（data protection keychain + 自有 access group）要 provisioning profile 签名 —— keyland **不做**（导出 + sync + 口令进钥匙串已覆盖需求）。

## 出问题先看这几条

- `ssh-add -l` 说 `invalid format`：指的 socket 不是 keyland 的。`keyland status` 看 `ssh 在听 …`。
- `Permission denied (publickey)`：`keyland status` 看那条身份是不是"可签"；带口令的先 `unlock`。
- `agent install` 之后没 socket、`agent.log` 不动：`pgrep -x SecurityAgent` 有进程 = 钥匙串弹窗被卡住（重编译过二进制，CDHash 变了），处置见 [security-model.md](security-model.md)。
- 同一数据目录起第二个 agent 会失败：`flock(agent.lock)` 保证全局一个。
