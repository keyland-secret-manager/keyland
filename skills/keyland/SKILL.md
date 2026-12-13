---
name: keyland
description: 在本机读取、存放、轮换 SSH 私钥与各类 token（凭据保管库）。当需要拿某条凭据、把新拿到的 key 存起来、轮换过期 token、查"这台机器上有哪些凭据 / 哪条快过期"、或把 SSH 私钥交给 ssh/git 用。值只在本机流动，默认不打进对话。
---

# keyland：本机凭据库

一条命令一件事的 CLI，值加密存在本机 SQLite，主密钥（KEK）在 macOS 登录钥匙串。**你手上的工具只能看见指纹与元数据，明文要用户自己开开关。**

## 两条不能自己绕的边界

1. **不要把明文值贴回对话。** 库里取值有专门的通道：`keyland get NAME --out PATH` 落到文件、或直接给要它的程序消费（`infisical`-兼容面、SSH agent）。你把自己的输出写进对话，值就跟着提示送出这台机器了。用户明确说"打给我看"才算授权。
2. **不要自己删条目。** `keyland rm` 会把轮换历史一起删掉，删了回不来。要先跟用户确认。

## 先看有什么

```zsh
keyland status                 # 库在哪、KEK 来源、条数、agent 在不在跑
keyland ls                     # 全库：kind / 项目 / 环境 / 名字 / 版本 / 字节数 / 指纹 / 到期
keyland ls --project home --kind ssh_key
keyland audit --limit 20       # 谁在什么时候读了/签了/换了哪条
keyland jobs ls                # 到期提醒与备份清理排程
```

`ls` 给的"指纹"是 `ghu_AAAA…ZZZZ`、`SHA256:…` 这类提示字段，**足够你认出是哪一条**，不需要取值。

## 存进去

```zsh
# token：形状对得上就先校验（粘贴截断当场报错）
keyland add GITHUB_TOKEN --value-from-file /tmp/token.txt
printf '%s' "$TOKEN" | keyland add GITHUB_TOKEN --stdin
keyland add WEBHOOK_SECRET --format github-webhook        # 本地能造的种类，现造现存

# SSH 私钥：真解析，不是存进去再说；自动记 SHA256 指纹
keyland add id_work --kind ssh_key --value-from-file ~/.ssh/id_work
keyland verify ssh --name id_work --pub ~/.ssh/id_work.pub   # 库里这条与磁盘上那把是不是同一把

keyland project add home --name 家里
keyland add NAME --project home --env prod
```

值别拼进命令行（进 shell history 与进程 argv）。`--stdin` / `--value-from-file` / `--value-from-env` 三条路。

形状对不上又确实要存（比如内部自建的 `ghp_` 前缀），加 `--force`，它会把不对在哪写进审计。

## 轮换

```zsh
keyland rotate NAME [--format TYPE]   # 只限本地能造的四类：hex32 / github-webhook / base64url32 / base62-40
keyland history NAME                  # 被换下来过哪些版本
keyland expires NAME --expires 2027-01-31
keyland expires NAME --clear
keyland gen ls                        # 种类表：谁能签发、干什么用
```

GitHub PAT、AWS key、Stripe key、JWT **本地造不出合法的**（形状能拼对但没人认）。这类要去对方网站重新签发，再 `keyland add NAME --stdin` 覆盖式存新的（先 `rm` 旧的要跟用户确认）。

轮换完记得提醒用户：**用它的那边也得换**——服务配置、webhook 设置、CI secret，旧值在那边并没有失效。

## 交给 ssh / git 用

```zsh
eval "$(keyland ssh-sock --print-env)"   # export SSH_AUTH_SOCK="…/ssh.sock"
keyland serve &                          # 或 keyland agent install 开机自启
keyland export ssh --name id_work --ssh-add
```

只签 ed25519；带口令的 key 要先 `keyland unlock NAME`（内存里留 `--ttl` 秒，`keyland lock NAME` 立刻收回）。库里存得进、导得出的 RSA/ECDSA 不会被列给 `ssh`，这是有意的（避免半支持状态）。

## 给官方 infisical CLI 当服务端

```zsh
keyland serve &                       # 127.0.0.1:<port>
export INFISICAL_URL_NO_UPDATE=http://127.0.0.1:<port>/api
export INFISICAL_TOKEN="$(keyland token)"
infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE ...
```

只读；写入类命令不实现（见 `docs/infisical-compat.md`）。

## 出错了

| 现象 | 怎么办 |
|---|---|
| `... 还没建库，先跑：keyland init` | 让用户先 `keyland init` |
| 钥匙串弹授权 | 正常：第一次访问 KEK 要用户点一次"始终允许" |
| `认不出这一条现在是哪种 token` | `keyland rotate NAME --format TYPE` 指定 |
| `名字 X 在 dev/prod 都有` | 加 `--env`；同名不同 kind 加 `--kind` |
| MCP 里 `item_get 没开` | 只能让用户本机重跑 `keyland mcp --allow-reveal`，你不能自己开 |

## 有 MCP 就别用 shell

客户端能挂 MCP 时优先用 MCP 工具（`item_list` / `item_add` / `item_rotate` / `audit_tail` …，边界与上面一致，且审计会记成 `mcp:<客户端名>`）：`keyland mcp --print-config` 出配置。这份 skill 是给只有 shell 的场景兜底的。
