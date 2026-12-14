<p align="center"><img src="icons/icon-full.svg" alt="keyland 图标" width="96"></p>

# keyland

macOS 原生的 SSH 私钥 / token 保管器，自己就是自己的服务端：值加密存在本机 SQLite，主密钥进登录钥匙串，并且**直接充当 OpenSSH 的 agent**（`SSH_AUTH_SOCK` 指过来就用，`~/.ssh` 里可以一个私钥都没有）。顺带实现了 Infisical 的只读 wire 接口，官方 `infisical` CLI 加个 `--domain` 就能读本机库。

```
$ keyland ls
KIND     PROJECT  ENV  NAME          HINT                                                SIZE                          UPDATED
ssh_key  work     dev  id_work       SHA256:lveo0GsbzMAgM2N46TN7P8pMLxDzs08v4xF/+77KOEM  399 B                         2026-12-10 08:55:17
token    work     dev  GITHUB_TOKEN  -                                                   25 B exp 2027-03-01 00:00:00  2026-12-10 08:55:17
```

[![CI](https://img.shields.io/github/actions/workflow/status/keyland-secret-manager/keyland/ci.yml?label=tests)](https://github.com/keyland-secret-manager/keyland/actions/workflows/ci.yml)
[![swift](https://img.shields.io/badge/swift-6.2_toolchain-F05138)](https://www.swift.org/download/)
[![macos](https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white)](docs/getting-started.md)
[![license: MIT](https://img.shields.io/badge/license-MIT-4b8bbe)](LICENSE)
[![docs](https://img.shields.io/badge/docs-在线文档站-2f6f4f)](https://keyland-secret-manager.github.io/keyland/)

## 装

[Releases](https://github.com/keyland-secret-manager/keyland/releases) 上就一个 `.app` —— CLI 就是它里面那份二进制：

```zsh
ditto -x -k Keyland-<版本>.app.zip ~/Applications
xattr -dr com.apple.quarantine ~/Applications/Keyland.app   # ad-hoc 签名、没公证
~/Applications/Keyland.app/Contents/MacOS/keyland link      # 软链到 ~/.local/bin/keyland
```

源码构建也只要三行：

```zsh
git clone https://github.com/keyland-secret-manager/keyland && cd keyland
swift build -c release          # .build/release/keyland
swift test                      # 全套约 80 s
```

## 三步用起来

```zsh
keyland init                                            # 建库，KEK 进登录钥匙串
printf 'ghp_…' | keyland add GITHUB_TOKEN --stdin       # 存（另有 --value-from-file / --value-from-env）
keyland add id_ed25519 --kind ssh_key --value-from-file ~/.ssh/id_ed25519

keyland serve &                                         # 常驻 agent（开机自启：keyland agent install）
eval "$(keyland ssh-sock --print-env)"                  # SSH_AUTH_SOCK 指过来
ssh -T git@github.com                                   # 签名走 agent，私钥不落盘

keyland backup --gen-passphrase                         # 备份；口令只打一次，抄进密码管理器
```

## 能力

| | |
|---|---|
| 存 | `ssh_key`（OpenSSH/PEM 私钥，自动记指纹）、`token`、`secret`；项目 + 环境分组，带到期日 |
| 加密 | 每项一把 DEK，两层 AES-256-GCM；KEK 只在登录钥匙串，库文件被拷走也是密文 |
| SSH agent | `ssh.sock` 上说 OpenSSH agent 协议，只签 ed25519；每次签名一行审计 |
| 官方 CLI | `infisical … --domain=…` 直接读本机库（只读，写命令明确报不支持） |
| 备份 / 换机 / 同步 | `.klb` 加密快照；`sync push/pull` 以备份为单位进 iCloud，冲突本地赢；口令可托管钥匙串（`--icloud-sync` 跟着换机器） |
| 菜单栏 | 列表 / 搜索 / 点一行复制 / 通知检测 / 有新版提示；要不要图标 `keyland config menu-bar` 说了算 |
| token | 本地能造的四类直接生成；provider 签发的只校验形状；`rotate` / `history` / `expires` |
| 到期与任务 | 7 天 / 1 天 / 已过期 三档提醒不刷屏；备份剪枝；每天查一次 GitHub 更新 |
| 插件 | `install` / `health` 两个钩子，把申请/续期步骤与健康检查挂到外部脚本 |
| MCP | 14 个工具，默认没有明文出口，`--allow-reveal` 才开 |
| 审计 | 签名 / 读取 / 备份 / 恢复都记账，只记指纹、字节数、文件名，不记明文 |

## 边界（别踩）

- **通知要 `.app` + 用户点一次允许**。裸二进制发不出通知（`ui notify` 报停在哪一格，菜单里也有一行检测）。
- **未签名、未公证**。ad-hoc 签名：重编译一次钥匙串就重新弹授权。
- **兼容面只读**。官方 CLI 的写命令打过来明确报不支持，不静默丢弃。
- **agent 只签 ed25519**。RSA/ECDSA 存得进、导得出，但不列给 `ssh`。
- **provider 签发的 token 不生成**（本地拼的形状对但没人认），只校验形状。
- **只有 macOS 14+**。没有 Linux/Windows/iOS。

## 文档

| | |
|---|---|
| [getting-started](docs/getting-started.md) | 从装到 `ssh -T` 成功，再到备份与换机器 |
| [cli](docs/cli.md) | 每个命令与参数 |
| [backup](docs/backup.md) | `.klb` 的格式、口令放哪儿、什么情况下解不开 |
| [ssh-agent](docs/ssh-agent.md) | agent 支持到什么程度；钥匙怎么到别的机器/应用 |
| [infisical-compat](docs/infisical-compat.md) | 官方 CLI 哪些命令能用、哪些永远不能用 |
| [mcp](docs/mcp.md) | 给模型用：14 个工具、为什么明文默认关 |
| [plugins](docs/plugins.md) | 写插件：钩子协议与 manifest |
| [security-model](docs/security-model.md) | 防什么、不防什么 |
| [roadmap](docs/roadmap.md) | 做了什么、不做什么 |
| [promo](docs/promo.md) | 推广素材：四张卡（1080×1440）+ 可直发的文案 |
| [DESIGN](docs/DESIGN.md) | as-built 设计文档（给改代码的人） |

## 许可

MIT，见 [LICENSE](LICENSE)。
