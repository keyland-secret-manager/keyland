<p align="center"><img src="icons/icon-full.svg" alt="keyland 图标" width="96"></p>

# keyland

macOS 原生的 SSH 私钥 / token 保管器。它自己就是自己的服务端:值加密存在本机 SQLite,主密钥(KEK)进登录钥匙串,并且**直接充当 OpenSSH 的 agent**——`SSH_AUTH_SOCK` 指过来,签名走 socket,私钥永远不落盘。顺带把 Infisical 的只读 wire 接口实现了,所以官方 `infisical` CLI 加个 `--domain` 就能读本机库。

```
$ keyland ls
KIND     PROJECT  ENV  NAME          HINT                                                SIZE                          UPDATED
ssh_key  work     dev  id_work       SHA256:lveo0GsbzMAgM2N46TN7P8pMLxDzs08v4xF/+77KOEM  399 B                         2026-12-10 08:55:17
token    work     dev  GITHUB_TOKEN  -                                                   25 B exp 2027-03-01 00:00:00  2026-12-10 08:55:17
```

[![CI](https://img.shields.io/github/actions/workflow/status/mizuka-wu/keyland/ci.yml?label=tests-210%20%E4%BE%8B)](https://github.com/mizuka-wu/keyland/actions/workflows/ci.yml)
[![swift](https://img.shields.io/badge/swift-6.2_toolchain-F05138)](https://www.swift.org/download/)
[![macos](https://img.shields.io/badge/macOS-14+-000000?logo=apple&logoColor=white)](#从源码构建)
[![license: MIT](https://img.shields.io/badge/license-MIT-4b8bbe)](LICENSE)
[![docs](https://img.shields.io/badge/docs-在线文档站-2f6f4f)](https://mizuka-wu.github.io/keyland/)

文档站:<https://mizuka-wu.github.io/keyland/>(VitePress,源文件就是下面的 `docs/*.md`;构建产物不入库,CI 里现编现发,所以线上永远跟某个 commit 一一对应)。

## 三十秒看懂它

1. **它是一个进程,不是一个服务。** `keyland serve` 起一个只监听 `127.0.0.1` 随机端口 + 一个用户专属 Unix socket 的 agent;短命令(`keyland get`)自己开库自己解,不依赖 agent 在跑。
2. **主密钥不进库。** 每条值一把独立 DEK;DEK 用 KEK 包起来存进库,KEK 在登录钥匙串(`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,不同步、不上云)。库文件被拷走 = 拿到一堆解不开的密文。
3. **明文只在内存里活一瞬间**,落盘的一律是 AES-256-GCM。唯一的例外是你自己写出去的备份文件:它的强度就等于你那条口令([docs/backup.md](docs/backup.md))。
4. **`ssh` 真的把它当 agent。** `ssh.sock` 上说 OpenSSH agent 协议,`~/.ssh` 里可以一个私钥都没有。

## 三百秒上手

```zsh
swift build -c release
alias keyland="$PWD/.build/release/keyland"      # 或者拷到 /opt/homebrew/bin

keyland init                                     # 建库 + KEK 进钥匙串 + default 项目
printf 'ghp_你的token' | keyland add GITHUB_TOKEN --stdin --project work --expires 2027-03-01
keyland add API_KEY --format hex32 --project work           # 自家用的 key:现造一条直接入库,不打屏
keyland add id_ed25519 --kind ssh_key --value-from-file ~/.ssh/id_ed25519 --project work
keyland serve                                    # 常驻 agent(或 keyland agent install 开机自启)
eval "$(keyland ssh-sock --print-env)"           # 把 SSH_AUTH_SOCK 指过来
ssh-add -l
ssh -T git@github.com                            # 签名走 agent,~/.ssh 里没有私钥
keyland backup --gen-passphrase                  # 抄下那条一次性口令;库或钥匙串出事时只有它救得回来(默认也会托管进钥匙串,同机恢复不再问)
```

完整走法(含 GitHub 侧要做什么、代理怎么绕、卸载要清几处)在 [docs/getting-started.md](docs/getting-started.md)。

## 现在能干什么

| | |
|---|---|
| 存什么 | `kind=ssh_key`(OpenSSH / PEM 私钥,解析校验后自动记 SHA256 指纹)、`token`、`secret`;按项目 + 环境分组,带到期日 |
| 加密 | 每项一把 DEK,两层 AES-256-GCM,`AAD` 绑 `item_id + version`;KEK 只在本机钥匙串,库文件里只有密文 |
| 取用 | `keyland get / ls / export`(`export ssh` 落成 `0600` 文件,已存在就拒绝),输出只走 stdout,永不进 `argv` |
| 当 OpenSSH agent 用 | `~/.ssh` 清空之后 `ssh-add -l` 仍列出身份、`ssh -T` 认证成功;每次签名一行审计 |
| 给官方 CLI 读 | `infisical secrets-manager secrets export / run --domain=http://127.0.0.1:<port>` 拿到的是我们库里的值(json / dotenv / yaml 都对得上官方 Go CLI 的格式) |
| 整库备份 | `keyland backup` 出 `.klb`(PBKDF2-HMAC-SHA512 60 万轮或本机 KEK);换机器逐条校验后写库,动手前自动留一份 pre-restore;口令可托管进钥匙串(`--no-keychain` 关掉,`--icloud-sync` 才跟着换机器) |
| 打成 app | `Scripts/build-app.sh` 出 `dist/Keyland.app`(`LSUIElement`、无 Dock、双击就是起 agent + 菜单栏):同一段提醒代码在 bundle 里发的就是真通知,`ui notify` 自查授权停在哪一格 |
| 菜单栏 | `keyland ui run`:列表 / 打字搜索 / 点一行复制 / 页脚下面一行**通知检测**(允许·被关·没问过·没打包 四种分开写)(默认 15 秒后清掉剪贴板,且只在内容仍是自己时清),到期条目单列一组标"还剩 3 天 / 已过期 2 天" |
| token 生成与轮换 | 本地能造的四类（`hex32`/`github-webhook`/`base64url32`/`base62-40`）`keyland gen` / `add --format` 直接造、`rotate` 换新的盖上（旧值进 `item_history`，`history` 看版本）；GitHub PAT、AWS、Stripe、JWT **只校验形状不生成**（本地拼的形状对但没人认），粘贴截断当场就报 |
| 到期提醒与定期清理 | `keyland serve` / `ui run` 里的 30 秒 tick 扫 `job` 表:还剩 7 天 / 1 天 / 已过期 各提醒一次(不刷屏,续期后重新提醒),备份按保留数剪(本地 14、云端 7);`keyland jobs ls \| run` 手跑 |
| 审计 | 每次签名 / 读取 / 备份 / 恢复 / 读托管口令落一行,只记指纹、字节数、文件名、口令来源,不记明文也不记口令 |
| 给模型用 | `keyland mcp` 把库挂成 MCP 服务（14 个工具，协议 2026-07-28）：默认只给指纹与元数据，唯一的明文出口 `item_get` 要本机用户带 `--allow-reveal` 才开，写入类工具连现造的值都不回显；审计记成 `mcp:<客户端名>`；`--print-config` 出客户端配置，只有 shell 的 agent 用 `skills/keyland/SKILL.md` |

## 现在还不干什么(别踩)

- **通知要先打包、再让用户点一次允许。** `UNUserNotificationCenter` 硬要 bundle identifier:裸二进制里 `ui run` 在菜单里明写"通知不可用",`serve` 与 `keyland jobs run` 把该发的打印出来(不静默丢掉);`Scripts/build-app.sh` 打完就是真通知,但第一次那个授权框得有人点(系统设置里改回来也行)。`keyland ui notify` 会把停在哪一格打出来。
- **没有 Developer ID 签名与公证。** 脚本默认 ad-hoc(`-s -`),够跑够发通知,但每次重编译 CDHash 都变 ⇒ 钥匙串会重新弹一次授权;那条要等签名身份。
- **兼容面只读。** 官方 `infisical` CLI 的写命令(`set / create / update / delete / revoke`)打过来会明确报不支持,不会静默丢弃——`--domain` 的 base URL 会被拼死成 `/api/v1/...`,`--url` 又同时决定身份端点,所以"把写改道到别的 host"这种绕法结构上不成立([docs/infisical-compat.md](docs/infisical-compat.md))。
- **ssh agent 只签 ed25519**。RSA / ECDSA 存得进、导得出,但 agent 不把它们列给 `ssh`(不列就不会被挑中),避免出现"看着能用、真用时报错"。
- 没有 `keyland run`(env 注入)、没有 `import` —— 都还没写。生成器只覆盖"接收方是我们自己"的那几类(`hex32` / webhook secret / base64url / base62);`ghp_` / `AKIA` 那种 provider 签发的**故意不生成**(本地拼的形状对但没人认),只校验形状。
- 只有 macOS 14+。没有 Linux/Windows,没有 iOS。

## 装与测

```zsh
git clone https://github.com/mizuka-wu/keyland && cd keyland
swift build -c release          # .build/release/keyland
swift test                      # 186 例,全绿约 75 s(含真跑 unix socket 与 OpenSSH agent 协议)
Scripts/build-app.sh            # dist/Keyland.app:菜单栏 + 真通知要跑这个(见 docs/getting-started.md)
```

零第三方 SwiftPM 依赖:`SQLite` 走系统库(`Sources/CSQLite` 的 modulemap),加密走 `CryptoKit`(AES-GCM / HKDF / Curve25519)+ `CommonCrypto`(AES-CTR、PBKDF2、openssh bcrypt-PBE)。理由是这是管密钥的东西,不想把供应链当信任边界的一部分。

CI（`.github/workflows/ci.yml`）在 `macos-latest` 上做四件事：`swift build` + `swift test`；**真跑一遍 CLI**（`init → add --stdin → add --format → expires → ls → jobs ls → ui dump → audit`，最后 `get` 回来的值必须和存进去的字节相同）；`./Scripts/build-app.sh` 打一次包（plist / 图标 / ad-hoc 签名 / `lsregister`，脚本坏不起来自安静）；把 `dist/Keyland.app` 存成 artifact。钥匙串在 CI 里不可用（未签名二进制访问会被阻塞），所以这些步骤走 `KEYLAND_INSECURE_KEK_FILE` 文件 KEK，每次调用都会打警告。

不想编也有现成的：[Releases](https://github.com/mizuka-wu/keyland/releases) 上就一个 `Keyland-<版本>.app.zip`（**一个 .app 就够了** —— CLI 就是 app 里那份二进制，`…/Contents/MacOS/keyland link` 软链到 `~/.local/bin`），加一份 `SHA256SUMS`（`shasum -a 256 -c SHA256SUMS`）。**ad-hoc 签名、没公证**：下载下来的 `.app` 得先 `xattr -dr com.apple.quarantine` 才打得开，而且重编译一次 CDHash 就变、钥匙串会重新弹授权 —— 所以日常还是 `swift build -c release` 更省事。发版动作就一句 `git tag vX.Y.Z && git push origin vX.Y.Z`：`release.yml` 先核对 tag 与 `AgentRouter.version` 一致（不一致直接失败），再跑测试、打包、发出去。

## 仓库结构

```
Sources/keyland/        CLI 入口(单文件分发)+ 菜单栏(MenuBar.swift)
Sources/KeylandCore/    库/加密/HTTP/UDS/agent 协议/备份/备份保留/恢复口令托管/LaunchAgent
Sources/CSQLite/        系统 SQLite 的 modulemap(不是第三方代码)
Tests/KeylandCoreTests/ 126 例
icons/                  图标设计稿:icon-full(AppIcon 与文档站)、icon-simple(菜单栏那份单色的)
Scripts/                build-app.sh 打包 + render-icon.swift(SVG→PNG,AppKit 自带解码)
docs/                   用户文档 + DESIGN(as-built)
.vitepress/ + package.json  文档站(VitePress,源就是 docs/;依赖与产物都不入库)
```

## 文档

| | |
|---|---|
| [docs/getting-started.md](docs/getting-started.md) | 从编译到 `ssh -T` 成功,再到备份与换机器 |
| [docs/cli.md](docs/cli.md) | 每个子命令与参数,以及真跑过的输出长什么样 |
| [docs/backup.md](docs/backup.md) | `.klb` 的字节布局、两种密钥来源、什么时候会解不开 |
| [docs/ssh-agent.md](docs/ssh-agent.md) | agent 协议支持到什么程度、带口令的 key 为什么要先 unlock |
| [docs/infisical-compat.md](docs/infisical-compat.md) | 哪些官方 CLI 命令能用、哪些命令改不动地址所以永远不能用 |
| [docs/mcp.md](docs/mcp.md) | 客户端怎么接、14 个工具各给什么、为什么明文默认关 |
| [docs/plugins.md](docs/plugins.md) | 写插件：申请/续期的步骤与健康检查怎么挂进来，钩子协议长什么样 |
| [docs/security-model.md](docs/security-model.md) | 防什么、不防什么,以及威胁边界的原话 |
| [docs/roadmap.md](docs/roadmap.md) | 已完成/进行中/没做,和为什么是这个顺序 |
| [docs/DESIGN.md](docs/DESIGN.md) | as-built 设计文档(含踩过的坑与验收记录) |

## 许可

MIT,见 [LICENSE](LICENSE)。
