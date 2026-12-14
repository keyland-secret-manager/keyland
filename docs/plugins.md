# 写插件

把"跟某个网站打交道"的事（申请/续期 token、定期看看还活着没有）挂进 keyland：一个目录、一个 `plugin.json`、几个脚本。到期提醒本身就是第一个健康检查，插件的健康检查走同一个出口（通知）。

## 装在哪儿

```
<数据目录>/plugins/github/
├── plugin.json
├── install.sh      ← 名字随你，manifest 里指
└── health.sh
```

`KEYLAND_PLUGIN_PATH=a:b`（冒号分隔）另加查找目录，**排在前面的说了算**；同名的后一个报"被跳过"。

## plugin.json

```json
{
  "name": "github",
  "label": "GitHub PAT",
  "formats": ["github-pat", "github-fine"],
  "hooks": { "install": "install.sh", "health": "health.sh", "generate": "gen.sh" },
  "needs_value": ["health"],
  "timeout": 20
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `name` | 是 | 小写字母/数字/`._-`，≤32；必须和目录名一致 |
| `label` | 否 | 给人看的名字 |
| `formats` | 否 | 管哪些 token 种类（`keyland gen ls` 的 id）；不写 = 不挑 |
| `hooks` | 是 | `install` / `health` / `generate` 至少一个；值是插件目录内的相对路径 |
| `needs_value` | 否 | 哪些钩子要明文。声明了才可能给，还要人显式 `--with-value` |
| `timeout` | 否 | 秒，1–300，默认 20 |

装歪了不跑，`keyland plugin check` 逐条报：名字不一致、路径带 `..`、脚本不是普通文件/不是你的/别人可写/没执行位。这层**不是沙箱**（脚本以你的身份跑），是把装错当场变成报错。

## 钩子怎么调

请求 JSON 走 **stdin**，响应 JSON 走 **stdout**，非 0 退出码 = 失败（stderr 尾巴进报错话）。输出 >1 MiB 掐掉，超时杀。环境变量是白名单（`PATH`/`HOME`/… + `KEYLAND_PLUGIN_NAME`/`_HOOK`/`_DIR`/`KEYLAND_HOME`）；keyland 自己的敏感路径（如 `KEYLAND_INSECURE_KEK_FILE`）**不递**。

```json
{
  "hook": "install",
  "plugin": "github",
  "reason": "rotate",
  "format": { "id": "github-pat", "label": "…", "issuer": "GitHub才能签发", "issuer_url": "https://github.com/settings/tokens" },
  "item": { "name": "GH", "project": "default", "env": "dev", "kind": "token", "version": 3, "expires_at": 1801324800, "hint": "ghp_live…c123" },
  "value": "ghp_…"
}
```

`value` 只在 `needs_value` 声明了**且**人给了 `--with-value` 时才有。自动路径（`jobs run`、`serve` 的 tick）**永远不递明文** —— `needs_value` 的 health 钩子会跳过并 warn 出"要手跑"。

### install → 申请/续期的步骤

```json
{"steps": [
  {"kind": "open",  "label": "去签一条", "url": "https://github.com/settings/tokens"},
  {"kind": "input", "name": "GH"}
]}
```

| kind | 干什么 | 要什么 |
|---|---|---|
| `open` | 打开网页 | `url` |
| `input` | 要人贴值回来（贴回来走 `keyland set NAME --stdin`） | `name`（缺省 = 被操作那条） |
| `copy` | 从库里取某条去填表 | `name` |
| `run` | 跑一条命令 | `command` |
| `note` | 一句话 | `label` |

拼错 kind、缺字段、空 `steps` 都当场报错（一步悄悄消失比报错伤人）。**没装插件**时默认步骤 = 说去哪儿（`issuer_url`）+ 要人贴。

### health → 健康检查

```json
{"state": "warn", "detail": "PAT 快到期了（41 天）"}
```

`ok` 不打扰人；`warn`/`error` 走通知（命令行 = 打印），去重键 = 插件 + 条目 + 档位 + detail（detail 变了会再提醒）。**每个条目调一次**（`item` 里只有元数据：名字/种类/提示/到期，相不相关你自己判）。

### generate → 生成方案

```json
{"value": "ghp_…"}
```

自定义 token 的生成方案（造 token 的下拉里多一种）。**内置能造的优先**（`hex32` 那类），插件只管自己的 `formats`；页面/CLI 都按 `format` 找到它。

## 命令

| 命令 | 干什么 |
|---|---|
| `keyland plugin ls` / `check [NAME]` | 装了哪些、能不能跑 / 逐条验 manifest 与脚本 |
| `keyland plugin install NAME\|SOURCE [--market M] [--force]` | 装：市场里的名字、zip URL、目录基址或本地目录；留装机记录（回源更新用） |
| `keyland plugin rm NAME` | 卸载（删整个插件目录） |
| `keyland plugin update` | 回源更新：内容哈希变了才换；手动放的（没记录）只报不动 |
| `keyland plugin init NAME [--label L]` | 模版脚手架：plugin.json + 三个钩子 + README |
| `keyland plugin marketplace add\|rm\|ls OWNER/REPO` | 市场清单（存库 meta；add 先验拉得到 marketplace.json） |
| `keyland plugin market` | 浏览所有市场里的插件（网页的市场区能一键装） |
| `keyland plugin steps [NAME] [--format F] [--with-value]` | 申请/续期步骤；`rotate` 撞到 provider 种类走的就是它 |
| `keyland plugin health [--name N] [--notify] [--with-value]` | 跑健康检查（不给 `--name` 就整库） |
| `keyland plugin call NAME HOOK [--name N] [--with-value]` | 直接调一个钩子，响应原样打出来（调试用） |

## 市场（照 Claude Code 的 marketplace 模式）

**市场 = 一个 GitHub 仓库**：仓库里 `.claude-plugin/marketplace.json`（根目录 `marketplace.json` 也认）列出插件 —— 名字、描述、来源：

```json
{
  "name": "my market",
  "plugins": [
    { "name": "hello-keyland", "description": "…", "source": "./marketplace/plugins/hello-keyland" },
    { "name": "other", "source": { "github": "owner/repo" } }
  ]
}
```

`source` 三种写法：市场仓库内的**相对路径**、`github:owner/repo[/path]`（或 `{"github":"…"}`）、URL（目录基址 `/` 结尾或 `.zip`）。`npm:` / `git+` **暂不支持**（明说，不装错）。

```sh
keyland plugin marketplace add owner/repo   # 把市场加进自己的清单
keyland plugin market                        # 浏览；网页的市场区一键装
keyland plugin install NAME                       # 按名字装（跨市场找第一个命中）
```

装的插件留一份 `keyland-install.json`（来源 + 内容哈希）：`keyland plugin update` 或网页「检查更新」回源对比，**变了才换**。官方市场就是本仓库（`keyland-secret-manager/keyland`）；那份 `.claude-plugin/marketplace.json` 兼容 Claude Code —— 同一个仓库两边都能当市场用。

## 一个能跑的例子

```sh
mkdir -p ~/Library/Application\ Support/keyland/plugins/github
cd ~/Library/Application\ Support/keyland/plugins/github
cat > plugin.json <<'JSON'
{"name":"github","label":"GitHub PAT","formats":["github-pat","github-fine"],
 "hooks":{"install":"install.sh","health":"health.sh"},"needs_value":["health"],"timeout":20}
JSON
cat > install.sh <<'SH'
#!/bin/sh
cat >/dev/null
echo '{"steps":[
  {"kind":"open","label":"签一条 PAT","url":"https://github.com/settings/tokens"},
  {"kind":"input","name":"GH"}
]}'
SH
cat > health.sh <<'SH'
#!/bin/sh
body=$(cat)
case "$body" in
  *'"value"'*) echo '{"state":"ok","detail":"手检查：拿到值"}' ;;
  *) echo '{"state":"warn","detail":"要明文才能查，手跑：keyland plugin health --name GH --with-value"}' ;;
esac
SH
chmod 755 install.sh health.sh

keyland plugin check github
keyland plugin steps --format github-pat
keyland plugin health --notify
```

调试：`keyland plugin call github install` 打原始响应；开发期 `KEYLAND_PLUGIN_PATH` 指到工作目录；`timeout` 调短免得等。
