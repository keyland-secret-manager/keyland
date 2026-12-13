# 给模型用：MCP 与 skill

模型已经能读 `keyland` 的输出，但"每问一句就 fork 一个进程、再猜参数拼命令行"不是接口：没有能力声明，没有权限边界，出了事也只有 `cli:uid501` 一条审计。`keyland mcp` 把库挂成 [MCP](https://modelcontextprotocol.io) 服务，客户端（Claude Desktop / Claude Code / Cursor / 任何 MCP 客户端）把每条工具当函数用，**权限与审计在这里才有地方落地**。

## 三十秒接上

```zsh
keyland mcp --print-config
```

```json
{
  "mcpServers": {
    "keyland": {
      "args": ["mcp"],
      "command": "/usr/local/bin/keyland",
      "env": { "KEYLAND_HOME": "/Users/you/Library/Application Support/keyland" }
    }
  }
}
```

整段贴进客户端的 MCP 配置（Claude Desktop 是 `claude_desktop_config.json`，Claude Code 用 `claude mcp add-json`，Cursor 是 `.cursor/mcp.json`）。`command` 必须是**绝对路径**、`env` 必须带上——客户端起的子进程不继承你当前 shell 的 `PATH` 与 `KEYLAND_HOME`，这两点错了的表现是"客户端里图标转两下就没了"，日志里什么也没有。

没配 `KEYLAND_HOME` 时那一段 `env` 会自动省略。

## 默认读不到明文

值一旦贴进对话，就可能跟着提示送出这台机器——那已经不是"本机的读取"了，是网络出口。所以：

| 工具 | 给什么 | 明文 |
|---|---|---|
| `vault_status` `agent_status` | 数据目录、KEK 来源、条数、agent 在不在跑 | — |
| `project_list` `project_create` | slug / 显示名 / id | — |
| `item_list` | 名字、kind、环境、版本、字节数、提示字段（`ghu_AAAA…ZZZZ`）、到期状态 | 否 |
| `item_history` `item_set_expiry` | 版本号、时间、原因 | 否 |
| `token_formats` | 种类表：谁能签发、干什么用 | — |
| `audit_tail` | 最近的审计行 | 否 |
| `item_add` `token_generate` `item_rotate` | "存好了 / v1→v2"，指回 `keyland get` | 不收不回 |
| `item_remove` | 删了几版 | 否 |
| **`item_get`** | **明文值** | **默认拒绝** |

```
item_get 没开：值进了对话就可能随提示送出这台机器，所以默认关。要明文请让本机用户重跑
keyland mcp --allow-reveal；只是认条目的话 item_list 的指纹就够。
```

开开关是本机用户的一次决定，不是模型能改的：`keyland mcp --allow-reveal`（`--print-config --allow-reveal` 会把这面旗一起写进客户端配置）。服务端仍然对每次成功读取写审计。

写入侧同理，方向反过来：`item_add`/`token_generate`/`item_rotate` **不把值回显出去**，现造的凭据只落库，要给人看就让他本机 `keyland get`。这样"生成一条新凭据"这件事可以完全不经模型。

## 工具表（14 个）

| 工具 | 一句话 |
|---|---|
| `vault_status` | 库在哪、主密钥在哪、有多少条 |
| `agent_status` | agent 在不在跑、Infisical 兼容面的地址（不含 bearer） |
| `project_list` / `project_create` | 项目命名空间（幂等） |
| `item_list` | 按项目/环境/kind 过滤，给指纹与元数据 |
| `item_get` | 明文，**默认关** |
| `item_add` | 存新条目：`value` / `value_from_file` / `format` 三选一 |
| `item_remove` | 删条目（轮换历史一起没） |
| `item_rotate` | 本地能造的四类换新，旧值进历史 |
| `item_history` | 被换下来过哪些版本 |
| `item_set_expiry` | 改/清到期日，提醒按新时间重发 |
| `token_formats` | 种类、谁能签发、干什么用 |
| `token_generate` | 现造并入库，值不返回 |
| `audit_tail` | 最近 N 条审计 |

`item_add` 的 `value_from_file` 是故意留的：私钥这种东西从磁盘进库比贴进参数干净——参数会进对话、进客户端日志、可能进遥测。

形状校验跟着 CLI 一套：`format` 认得出来就先验形状，`ghu_` 开头却填进 `github-pat` 会当场被拒并说明差在哪，`force: true` 才放行。`kind=ssh_key` 会真解析私钥（不是"存进去再说"），自动记 `SHA256:` 指纹；老式 PEM 与带口令的 key 会各附一句提醒。

## 审计认得出是哪个客户端

客户端在 `initialize` / `server/discover` 里报的名字会带进审计行：

```
WHEN                 ACTOR        ACTION  PROJECT  ITEM            KIND   OK  DETAIL
2026-12-13 02:11:14  mcp:claude   update  default  webhook_secret  token  y   v2 轮换（github-webhook）
2026-12-13 02:11:14  mcp:claude   reveal  default  webhook_secret  token  y   env=dev v1 bytes=40
2026-12-13 02:11:14  cli:uid501   add     default  webhook_secret  token  y   env=dev bytes=40
```

同一台机器上 Claude 和 Cursor 读了同一条凭据，事后分得清是谁。客户端没报名字就是 `mcp`。

## 协议细节（踩坑记录用）

- 服务的是现行版本 **2026-07-28**：版本随每条请求的 `params._meta["io.modelcontextprotocol/protocolVersion"]` 走，`server/discover` 是发现方法，`initialize` 握手已可选。`_meta` 里给了不认的版本回 `-32022` 并列出我们认的版本，**不装懂**。
- 还在跑老握手的客户端（`2024-11-05` … `2025-11-25`）照接：`initialize` 要哪代答哪代。两代在我们的行为上没区别（只有 `tools`），把老客户端挡在门外只会让它不能用。
- `tools/list` 结果带 `resultType: "complete"`、`ttlMs`、`cacheScope: "private"`——条目名字与指纹是本机私有数据，别让客户端拿去共享缓存。
- 工具自己的失败（缺参数、找不到条目、明文没开）走 `result.isError = true` + 一句能照着改的话，不是 JSON-RPC 错误；`-32602` 只留给"没有这个工具"这类协议级问题。
- 通知（`notifications/*`，没有 `id`）一律不回话。
- **stdout 上只许有 MCP 消息**（规范里是 MUST NOT），日志全走 stderr。stdio 到 EOF 就干净收摊，这是规范的优雅关闭信号。

## skill

仓库根的 `skills/keyland/SKILL.md` 是给没有 MCP 只有 shell 的 agent 用的（Claude Code 的 skill、或者你贴进系统提示的一段）：能干什么、值不走哪几条路、常用命令、以及和 MCP 一样那两条边界。装法就是让它出现在 agent 的 skills 目录里：

```zsh
ln -s "$PWD/skills/keyland" ~/.claude/skills/keyland
```

两者选一个就够：能挂 MCP 就挂 MCP（有类型、有权限位、有审计），挂不了的场景用 skill。
