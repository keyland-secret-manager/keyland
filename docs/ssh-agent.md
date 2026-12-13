# 当 OpenSSH 的 agent 用

`keyland serve` 在数据目录里开一个 `ssh.sock`(0600),上面说的是 **OpenSSH 的 agent 协议**,不是 HTTP。把它指过去就行:

```zsh
eval "$(keyland ssh-sock --print-env)"    # export SSH_AUTH_SOCK="…/ssh.sock"
```

`ssh`、`git`、IDE、`ssh-add` 说的都是这个协议,它们不需要知道背后是 keyland。

## 支持的到什么地方

| 消息 | 行为 |
|---|---|
| `SSH2_AGENTC_REQUEST_IDENTITIES` | 列库里可签的 `ssh_key` 条目 + `ssh-add` 临时加进来的,comment 是 `keyland:<项目>/<环境>/<名字>` |
| `SSH2_AGENTC_SIGN_REQUEST` | **只签 ed25519**。`flags` 里带确认位的一律拒(不做确认式签名) |
| `SSH2_AGENTC_ADD_IDENTITY` | 收进**临时表**(内存,不落库),`ssh-add <库里没有的文件>` 就是这个效果 |
| `SSH2_AGENTC_REMOVE_IDENTITY` | 撤临时表里的那条 |
| `SSH2_AGENTC_REMOVE_ALL_IDENTITIES` | **只清临时表**,库里的条目一条都不会少 |
| `SSH2_AGENTC_EXTENSION`(含 `session-bind@openssh.com`) | 回 `SSH_AGENT_EXTENSION_FAILURE` |
| `SSH2_AGENTC_ADD_IDENTITY_CONSTRAINED` | 拒(不支持约束,不假装收下) |
| 其它未知消息 | 回 `SSH_AGENT_FAILURE`,**不断连接**(真客户端会在同一条连接上继续问别的) |

帧格式按上游:`uint32 长度 + payload`,长度不含自己;`IDENTITIES_ANSWER` 的条目数是 `uint32`。这些看着是细节,但漏掉长度头的话 `ssh-add -l` 立刻 `invalid format`——M3 真的踩过,测试里也留了一条真 socket 往返(`SSHAgentSocketTests`)。

`session-bind` 为什么诚实拒绝:客户端认证成功后问这个,是让 agent 验一次服务器对 session id 的签名,好喂 `restrict-destination` 的**目标约束**。我们连约束都不支持,没有可喂的东西,所以回扩展失败;`ssh` 对这个失败是无感的,认证照常完成(实测)。

## 只签 ed25519

RSA / ECDSA 的签名要手写字节布局(`ssh-rsa` blob、`SecKeyCreateSignature` 的 DER↔raw 转换),写错一位就是"看起来能用、真用时报错"。所以现在的策略是**干脆不把它们列给 `ssh`**:库里存得进、`keyland export ssh` 导得出,但 agent 不列 —— 不列就不会被挑中,不会出现半支持状态。要临时用 rsa key,`ssh-add` 那个文件即可(进临时表,`keyland status` 会显示"另有 N 条")。

## 带口令的私钥:必须先 unlock

不是实现取巧,是格式使然:openssh 新格式私钥加了口令后,连公钥部分的密钥标量都是加密的(bcrypt-PBKDF + aes256-ctr),没有口令就推不出公钥 —— 而"列身份"这一步就要给公钥。所以:

```
$ keyland unlock id_work
口令：
可以签了 ✓ 到期 2026-12-10 10:02:11（到期后 agent 自己收回）
```

- 口令四种给法:`--stdin`、`--passphrase-from-file P`、`--passphrase-from-env V`、交互式输入(推荐,别写进参数)。
- `--ttl 秒` 决定内存里留多久,到期 agent 自己收回;`keyland lock id_work` 立刻收回。
- 锁着的时候 `ssh` 的表现是 `Permission denied (publickey)` —— 因为那条身份根本没被列出去。
- 解锁状态是**每条**独立的,不是全局开关。审计里对应 `agent_unlock` / `agent_lock`。

## 用起来长什么样

```
$ keyland status | tail -4
ssh     在听 /Users/wuyiwei/Library/Application Support/keyland/ssh.sock
条目                指纹                                                  状态
work/dev/id_work  SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A  可签

$ ssh-add -l
256 SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A keyland:work/dev/id_work (ED25519)
```

真机验过的组合(服务端是容器里的 alpine + openssh sshd,听 `127.0.0.1:2222`,`PasswordAuthentication no`,只放公钥):

| 场景 | 结果 |
|---|---|
| `SSH_AUTH_SOCK=… ssh -p 2222 root@127.0.0.1` | 认证成功,`~/.ssh` 里没有任何私钥文件 |
| launchd 起的 agent + 真钥匙串 KEK | 同上(`keyland agent install` 那条路) |
| 带口令的 key,锁着 | `Permission denied (publickey)` |
| 带口令的 key,`unlock` 后 | 认证成功;`lock` 之后又 `Permission denied` |
| `ssh-add <库里已有的 key>` | 不产生重复身份 |
| `ssh-add -D` | 客户端固定打 `All identities removed.` —— 那句是 `ssh-add` 的措辞,和后端删了什么无关 |

## 钥匙怎么到别的机器 / 别的应用

| 要什么 | 走哪条 | 说明 |
|---|---|---|
| 给服务器 / GitHub 授权这把钥匙 | `keyland install ssh --name X --target user@host`，或 `keyland export ssh --name X --icloud` 把公钥放 iCloud Drive | 公钥是公开材料，随便发 |
| 自己另一台机器上要用同一把私钥 | `keyland sync push` → 另一台 `keyland sync pull` | 加密容器（`.klb`），口令可以托管进 iCloud 钥匙串 |
| 装进别的应用（1Password / Secretive 那类） | 菜单栏那一行 **⌥-点「分享…」**，或 `export ssh --dest` 导出文件自己送 | 私钥要两步确认，且**只分享导出的文件**（明文贴进分享面板 = 贴进对方应用的剪贴板历史） |
| 装进 iPhone 上的 SSH 应用（moshi / Shellfish 那类） | 菜单栏点一行**复制到剪贴板**（通用剪贴板跨设备）→ 目标应用里粘贴；或 ⌥-「分享…」→ AirDrop 文件 | 交互就到"列表 + 复制"为止，不做更多（iOS 侧要轻客户端的话也按这个来） |

**Apple 自家的 iCloud 钥匙串 SSH 通道，第三方进不去**（实测 + 文档核实过，2026-12）：

- 系统 `ssh` 那个"SSH 钥匙串"条目存的是**口令**不是私钥，在受限 access group `com.apple.ssh.passphrases` 里，只有 Apple 签名的 `/usr/bin/ssh` 持有该 entitlement —— 第三方应用读不到也写不了（`codesign -d --entitlements /usr/bin/ssh` 看得到）。
- "Passwords 应用里的 SSH Keys"这个东西**不存在**：Passwords 支持的类型只有密码 / passkey / 验证码 / Wi-Fi / 共享组（Apple 支持文档 120758）。
- 真正可行的系统机制是 **data protection keychain + 自有 access group（`<TEAM_ID>.<BUNDLE_ID>`）+ `kSecAttrSynchronizable`** —— 但它要 provisioning profile 签名的 bundle，`ssh` 也不会自动用它。**keyland 不做这条**（2026-12-13 定）：上面三条已经覆盖"到别的机器 / 别的应用"，Apple 的通道本来就对第三方关闭。

## 出问题先看这几条

- **`ssh-add -l` 说 `invalid format`**:你指的 socket 不是 keyland 的(或者压根没有 agent 在听)。`keyland status` 看 `ssh 在听 …` 那行。
- **`Permission denied (publickey)`**:先 `keyland status` 看那条身份是不是"可签";带口令的先 `keyland unlock`。
- **`keyland agent install` 之后没有 socket、`agent.log` 一个字不写**:`pgrep -x SecurityAgent` 有进程就是钥匙串弹窗被卡住 —— 你重新编译过二进制,CDHash 变了,老条目的 ACL 不认它。处置在 [security-model.md](security-model.md)。
- **同一数据目录起第二个 agent** 会失败:`flock(agent.lock)` 保证全系统一个 agent 摸同一个库。
