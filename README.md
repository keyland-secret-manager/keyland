<p align="center"><img src="icons/icon-full.svg" alt="keyland 图标" width="96"></p>

# keyland

macOS 原生的本地 SSH 密钥与 Token 保管器。自己就是自己的服务端：所有值用两层 AES-256-GCM 加密存在本机 SQLite，主密钥托管在 macOS 登录钥匙串；开箱带**浏览器管理页、菜单栏图标、命令行 CLI、内置 OpenSSH agent、iCloud 快照同步、插件市场和 MCP 服务**，单 `.app` 零外部依赖。

[![CI](https://img.shields.io/github/actions/workflow/status/keyland-secret-manager/keyland/ci.yml?label=tests)](https://github.com/keyland-secret-manager/keyland/actions/workflows/ci.yml)
[![swift](https://img.shields.io/badge/swift-6.2_toolchain-F05138)](https://www.swift.org/download/)
[![macos](https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white)](docs/getting-started.md)
[![license: MIT](https://img.shields.io/badge/license-MIT-4b8bbe)](LICENSE)
[![docs](https://img.shields.io/badge/docs-在线文档站-2f6f4f)](https://keyland-secret-manager.github.io/keyland/)

## 为什么做 keyland

开发者的密钥和 Token 往往散落在 `~/.ssh`、`.env`、备忘录和不同电脑里：换一台 Mac 要重新折腾私钥，Token 过期了才发现服务报错，外部平台签发的凭据又不想放进第三方云端。

keyland 的目标很明确：**把个人多台 Mac 的 SSH 密钥与 Token 收口到一个本地优先、可审计、跨机可对齐的原生工具里**。

- **密钥收口**：私钥只进库或装入 `~/.ssh`，对外分发只走公钥；支持导入已有 `~/.ssh` 私钥，默认按 OpenSSH 规范命名，多台 Mac 共用同一套密钥对时不用处处写 `-i`。
- **Token 生命周期**：既能本地生成，也能录入外部平台签发的 Token，统一管理到期时间、版本历史、健康检查与插件续期向导。
- **多机同步与灾备**：以不可变的 `.klb` 加密快照为单位通过 iCloud 同步，支持条目级「共享 / 仅本机」作用域、dry-run 预检与逐条冲突裁决。
- **零侵入融入开发流**：直接充当 OpenSSH agent、兼容官方 `infisical` CLI 只读接口，并提供面向 AI 的 MCP 工具集。

## 安装与上手

### 方式一：下载 `.app`（推荐）

从 [Releases](https://github.com/keyland-secret-manager/keyland/releases) 下载 `Keyland-<版本>.app.zip`，解压拖入 `~/Applications`：

```zsh
ditto -x -k Keyland-<版本>.app.zip ~/Applications
xattr -dr com.apple.quarantine ~/Applications/Keyland.app   # 当前为 ad-hoc 签名、未公证
open ~/Applications/Keyland.app
```

首次双击 `Keyland.app` 会弹窗引导建库，并自动把 `keyland` 命令链入 `PATH`；之后可直接在菜单栏点「管理页面…」打开浏览器工作台，或勾选「开机启动」随系统登录拉起。

### 方式二：源码构建

```zsh
git clone https://github.com/keyland-secret-manager/keyland && cd keyland
swift build -c release          # 产物位于 .build/release/keyland
swift test                      # 运行全套测试
```

### 命令行快速体验

```zsh
keyland init                                            # 建库，KEK 进登录钥匙串
keyland ui page                                         # 打开浏览器四 Tab 管理工作台
keyland add id_ed25519 --kind ssh_key                   # 内存生成 ed25519 密钥对（零落盘）
printf 'ghp_…' | keyland add GITHUB_TOKEN --stdin       # 录入外部签发 Token

keyland serve &                                         # 启动本地常驻 agent
eval "$(keyland ssh-sock --print-env)"                  # 将 SSH_AUTH_SOCK 指向 keyland
ssh -T git@github.com                                   # 签名在进程内完成

keyland sync push --gen-passphrase                      # 导出共享条目为 .klb 快照并推至 iCloud
```

## 核心能力

| 模块 | 当前已实现 |
|---|---|
| **四 Tab 网页管理台** | 内嵌于二进制（`GET /manage`），token 仅活在 URL fragment 与 `sessionStorage` 并即时擦除地址栏；拆分 **密钥 / Token / 插件 / 同步** 四个 Tab，带顶部搜索、内联编辑、Modal/Drawer/Toast 交互与设置抽屉 |
| **SSH 密钥全流程** | 支持生成 ed25519 / ecdsa-p256 / rsa-2048/3072/4096（全程内存零落盘）、导入本机已有 OpenSSH/PEM 私钥、留空按 OpenSSH 默认名生成；装入 `~/.ssh` 支持幂等识别、冲突三选（覆盖 / 换名 / 取消）及覆盖前 `0600` 回滚备份；删除时按 SHA-256 内容哈希识别并可选清理已装副本；对外分享与 iCloud 落点严格只放公钥 |
| **内置 SSH Agent** | `ssh.sock` 实现 OpenSSH agent 协议（ed25519），支持加口令密钥临时解锁（TTL）与每次签名审计 |
| **Token 生命周期** | 支持内置与插件 `generate` 方案生成、外部签发 Token 单条/批量录入与形状校验；到期统计卡、版本历史（`item_history`）、内联修改到期日/提示、插件健康检查与续期向导 |
| **多机同步与灾备** | `.klb` 加密快照容器（PBKDF2-HMAC-SHA512 60 万轮或本机 KEK 派生）；支持条目级 `shared / local` 作用域（推送只出共享，本地灾备全量）；网页与 CLI 均支持 dry-run 预检、口令拉取、逐条选择云端/本地覆盖，以及恢复口令钥匙串托管 |
| **插件与市场** | 采用 `.claude-plugin/marketplace.json` 市场模式，支持自定义市场地址、在线安装/回源更新；提供 `install` / `health` / `generate` 三类钩子，官方市场内置 `github` 插件 |
| **菜单栏与系统集成** | 菜单栏支持搜索、二级菜单快速复制/分发公钥/装入 `~/.ssh`、开机启动（`SMAppService` 登录项）与自动更新重启；支持 7 天 / 1 天 / 已过期系统通知 |
| **生态兼容与 AI** | 兼容官方 `infisical` CLI 只读面（`--domain` 直连本机）；内置 14 个 MCP 工具，默认关闭明文出口（显式 `--allow-reveal` 才开启）；全链路操作审计，永不记录明文 |

## 明确边界

- **私钥红线**：UI 与分享通道永不输出私钥，私钥的唯一落盘出口是「装入 `~/.ssh`」，对外分享与 iCloud 同步盘仅允许公钥。
- **SSH Agent 算法范围**：生成、存库与装入 `~/.ssh` 支持 ed25519 / ECDSA / RSA，但内置 `ssh.sock` agent 当前只签 ed25519。
- **签名与公证**：当前版本为 ad-hoc 签名、未公证；首次运行需去隔离属性，重新编译后钥匙串会再次请求授权。
- **系统与通知**：仅支持 macOS 14+；系统通知与 `SMAppService` 登录项需通过 `Keyland.app` 运行生效。
- **兼容面只读**：Infisical 兼容接口只读，写请求会明确报错拒绝。

## 后续目标

- **正式签名与分发**：引入 Apple Developer ID 签名、公证与 Homebrew Formula，消除首次运行拦截。
- **更顺手的迁移与注入**：补齐 `keyland import ssh-dir` / `import infisical` 批量迁移与 `keyland run -- cmd` 进程级环境变量注入。
- **更完整的 SSH Agent**：扩展内置 agent 对 RSA / ECDSA 的签名支持。
- **更丰富的插件生态**：围绕常用云厂商与开发平台扩充官方市场插件（申请步骤、到期探测、生成方案）。

## 文档

| 文档 | 说明 |
|---|---|
| [快速开始](docs/getting-started.md) | 安装、首次建库、配置 SSH agent 与多机备份 |
| [命令参考](docs/cli.md) | 全部 CLI 子命令与参数说明 |
| [备份与同步](docs/backup.md) | `.klb` 容器格式、作用域语义、口令托管与冲突处理 |
| [SSH Agent](docs/ssh-agent.md) | agent 支持范围与 `~/.ssh` 公私钥边界 |
| [Infisical 兼容](docs/infisical-compat.md) | 官方 CLI 兼容命令清单与限制 |
| [MCP 接入](docs/mcp.md) | 14 个 MCP 工具说明与明文安全策略 |
| [插件开发](docs/plugins.md) | 钩子协议、manifest 规范与市场结构 |
| [安全模型](docs/security-model.md) | 加密方案、威胁边界（防什么、不防什么） |
| [路线图](docs/roadmap.md) | 已完成里程碑、后续计划与明确不做的事 |
| [设计文档](docs/DESIGN.md) | 面向贡献者的架构与演进记录 |

## 许可

MIT，见 [LICENSE](LICENSE)。
