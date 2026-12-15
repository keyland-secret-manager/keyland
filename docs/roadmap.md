# 路线图

## 已做

| | |
|---|---|
| M1–M4 | 加密库、OpenSSH agent、Infisical 只读兼容面、菜单栏、定期 job、审计、打包成 `.app` |
| M5 | token 形状表（本地能造四类、provider 只校验）、`set`/`rotate`/`history`/`expires`、插件钩子（[plugins](plugins.md)）、多设备同步（[backup](backup.md)）、更新监测 |
| M6–M10 | 通知检测、SSH 分发（`install --target` / `--icloud` / 装进 `~/.ssh`）、一个 `.app` 发版 + `keyland link`、菜单栏/云两个开关、GitHub 更新监测 |

## 在做（要等外部条件）

| 等什么 | 做什么 |
|---|---|
| Apple Developer 身份（月底） | Developer ID 签名 + 公证 + stapling、沙盒 entitlements、brew formula |
| 你自己先用一轮 | 真库 init + `.app` 进 `/Applications` + `agent install`，当第一个用户 |

## 想做（实测发现的，按值不值得排）

| 事项 | 为什么值得 |
|---|---|
| iOS 轻客户端（列表 + 复制公钥） | 把公钥带给 moshi/Shellfish 那类应用；交互锁死在"列表 + 复制"，不做重机制（私钥不出库，M17） |
| RSA / ECDSA 的 agent 签名 | 现在只签 ed25519；要手写 `ssh-rsa` blob 与 DER↔raw，必须配 `ssh-keygen` 交叉验证 |
| `keyland run -- NAME=… -- cmd` | 比 `get > 环境变量` 少一次明文落地 |
| `keyland import ssh-dir` / `import infisical` | 首次迁移最烦的一步 |
| 明文值在 UI 里的复制/遮罩策略 | 现在点一行就是复制 |
| 兼容层错误码语义 | 项目不存在时回的码不对（官方 CLI 不看，别的客户端看） |
| `--pub` 支持 stdin | 现在得先落个文件 |
| 明文缓冲的强保证 | 现在清零是尽力；要强保证得换自定义缓冲区 |
| Secure Enclave / 硬件绑定 KEK | 换机就解不开是现在的代价 |

## 明确不做

多用户 / RBAC / 组织、35 种云集成、PAM、PKI 与动态密钥、folders、服务端多实例协调、Webhook、E2EE 客户端加密（模型就是"你自己机器上的服务端加密"）、Linux/Windows、把官方 `infisical agent` 指到本机、SSH 私钥进 Apple 的 iCloud 钥匙串（自有 access group）—— 导出到 iCloud + 加密库进 iCloud + 口令进钥匙串已覆盖需求，Apple 那条通道本来就对第三方关闭（[ssh-agent](ssh-agent.md)）。
