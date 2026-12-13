# 给模型用：MCP 与 skill

`keyland mcp` 把库挂成 [MCP](https://modelcontextprotocol.io) 服务，客户端（Claude Desktop / Claude Code / Cursor…）把每条工具当函数用。存在的理由：**权限与审计在这里才有地方落地** —— 让模型 shell 里 `keyland get`，值就直接进对话了。

## 接上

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

整段贴进客户端配置。两个坑：`command` 必须**绝对路径**，`env` 要带 `KEYLAND_HOME` —— 客户端起的子进程不继承你 shell 的 `PATH`。错了的表现是"图标转两下就没了"。

## 默认读不到明文

值贴进对话就可能随提示送出这台机器 —— 那是网络出口，不是本机读取。所以：

| 给什么 | 明文 |
|---|---|
| `vault_status` `agent_status` `project_list` `project_create` `token_formats` | — |
| `item_list` `item_history` `item_set_expiry` `audit_tail` `item_remove` | 否（指纹/字节数/元数据） |
| `item_add` `token_generate` `item_rotate` | **收了值也不回显**（现造的只落库，要看得本机 `keyland get`） |
| `item_get` | **默认拒绝** |

`item_get` 要本机用户带 `keyland mcp --allow-reveal` 重启服务才开（`--print-config --allow-reveal` 会把旗写进配置）—— 这是用户的一次决定，模型改不了。

## 工具表（14 个）

| 工具 | 一句话 |
|---|---|
| `vault_status` / `agent_status` | 库在哪、agent 在不在跑（不含 bearer） |
| `project_list` / `project_create` | 项目命名空间（幂等） |
| `item_list` | 按项目/环境/kind 过滤，给指纹与元数据 |
| `item_get` | 明文，**默认关** |
| `item_add` | `value` / `value_from_file` / `format` 三选一（`value_from_file` 是故意留的：私钥从磁盘进库比贴进参数干净） |
| `item_remove` | 删条目（历史一起没） |
| `item_rotate` / `item_history` | 换新（旧值进历史）/ 看历史 |
| `item_set_expiry` | 改/清到期日 |
| `token_formats` / `token_generate` | 种类表 / 现造入库（值不返回） |
| `audit_tail` | 最近 N 条审计 |

形状校验与 CLI 一套：`format` 认得出就先验，`force: true` 放行；`kind=ssh_key` 真解析私钥并记指纹。

## 审计认得出是谁

客户端在 `initialize` / `server/discover` 报的名字进审计行（`mcp:claude`、`mcp:cursor`），和 `cli:uid501`、`http:uds` 分得开；没报名字就是 `mcp`。

## 协议

- 现行 **2026-07-28**：版本走 `params._meta`，`server/discover` 发现，`initialize` 握手可选；不认的版本回 `-32022` 并列出认的版本，不装懂。老客户端（`2024-11-05` 起那几代）照接。
- 工具自身的失败走 `result.isError` + 一句能照着改的话；`-32602` 只留协议级问题。通知不回话。
- stdout 只许有 MCP 消息，日志走 stderr；stdio 到 EOF 干净收摊。

## skill

`skills/keyland/SKILL.md` 给没有 MCP 只有 shell 的 agent（`ln -s "$PWD/skills/keyland" ~/.claude/skills/keyland`）：常用命令 + 和 MCP 一样的边界。能挂 MCP 就挂 MCP（有类型、有权限位、有审计）。
