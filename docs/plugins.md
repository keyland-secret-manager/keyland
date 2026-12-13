# 写插件

keyland 本身只管两件核心的事：把值加密存好、把 SSH agent 装上。**去对方那儿申请 / 续期一条 token、
定期替你看看这条还活着没有** —— 这类"跟某个网站或系统打交道"的事做成插件：一个目录、一个
`plugin.json`、几个脚本。到期提醒本身就是第一个健康检查（[getting-started.md](getting-started.md) 里那三档），
插件的健康检查走同一个出口：检测在插件里、通知是 keyland 给的能力、怎么响应是你的事。

## 装在哪儿

```
<数据目录>/plugins/github/
├── plugin.json
├── install.sh        ← 名字随你，manifest 里指
└── health.sh
```

`KEYLAND_PLUGIN_PATH=a:b`（冒号分隔）另加查找目录，排在**前面的说了算** —— 开发时插件放别处就靠它。
两个目录里同名的插件：前一个可用，后一个在 `keyland plugin ls` 里报"同名被跳过"，不静默消失。

## plugin.json

```json
{
  "name": "github",
  "label": "GitHub PAT",
  "formats": ["github-pat", "github-fine"],
  "hooks": { "install": "install.sh", "health": "health.sh" },
  "needs_value": ["health"],
  "timeout": 20
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `name` | 是 | 小写字母/数字/`._-`，≤32 字符；**必须和目录名一致**（认哪个都不至于认错） |
| `label` | 否 | 给人看的名字 |
| `formats` | 否 | 管哪些 token 种类（`keyland gen ls` 的 id）；空 / 不写 = 不挑 |
| `hooks` | 是 | `install` / `health` 至少一个；值是插件目录内的**相对路径** |
| `needs_value` | 否 | 哪些钩子要拿明文。声明了才可能给，而且还要人显式点过头 |
| `timeout` | 否 | 秒，1–300，默认 20。到点杀 |

装歪了就不跑，`keyland plugin check` 逐条报：名字和目录不一致、路径带 `..` 或绝对路径、
脚本不是普通文件 / 不是你属主 / 别人也能写 / 没可执行位。这层**不是沙箱**（脚本以你的用户身份跑，
能干的就是你能干的），是把"装错了"当场变成一行报错，而不是三天后一个跑歪的钩子。

## 钩子怎么调

请求 JSON 走 **stdin**，响应 JSON 走 **stdout**，退出码非 0 = 失败（stderr 的最后三行进报错话）。
输出超过 1 MiB 掐掉；超时杀。环境变量是白名单：`PATH`/`HOME`/`USER`/`SHELL`/`LANG`/`LC_ALL`/`TMPDIR`
加 `KEYLAND_PLUGIN_NAME`、`KEYLAND_PLUGIN_HOOK`、`KEYLAND_PLUGIN_DIR`、`KEYLAND_HOME` ——
`KEYLAND_INSECURE_KEK_FILE` 这类 keyland 自己的敏感路径**不会**传出去。

```json
{
  "hook": "install",
  "plugin": "github",
  "reason": "rotate",
  "format": { "id": "github-pat", "label": "GitHub 经典 PAT（…）", "usage": "…",
              "issuer": "GitHub才能签发", "issuer_url": "https://github.com/settings/tokens" },
  "item": { "name": "GH", "project": "default", "env": "dev", "kind": "token",
            "version": 3, "expires_at": 1801324800, "hint": "ghp_live…c123" },
  "value": "ghp_…"
}
```

`value` 只在两个条件都成立时才有：manifest 的 `needs_value` 里声明了这个钩子，**且**人显式给了
`--with-value`。没有它钩子照样能干活 —— 步骤本来就不该需要值。

### install：申请 / 续期的步骤

```json
{"steps": [
  {"kind": "open",  "label": "去签一条（勾 repo 权限）", "url": "https://github.com/settings/tokens"},
  {"kind": "input", "name": "GH"}
]}
```

`kind` 五种：

| kind | 干什么 | 要什么 |
|---|---|---|
| `open` | 打开网页 | `url` |
| `input` | 要人贴一个值回来 | `name` = 贴回来存进哪个条目（缺省就是被操作的那条） |
| `copy` | 从库里取某条去填表 | `name` = 条目名 |
| `run` | 跑一条命令 | `command` |
| `note` | 就一句话 | `label` |

拼错的 kind、`open` 缺 `url`、`run` 缺 `command`、`steps` 是空数组 —— 都当场报错。一条步骤悄悄
消失比报错伤人得多。`input` 那一步 keyland 会顺手打一行"贴回来"：

```
printf '…' | keyland set GH --stdin --format github-pat
```

（`set` 把新值盖到已有条目上，旧值进 `item_history`，`--format` 顺手校验形状，提示字段跟着换。）

**没装插件时的默认步骤**就是"说去哪儿 + 要人贴"：provider 签发的东西本地只能造出没人认的废品
（`gen ls` 里那句话），所以默认步骤会把 `issuer_url` 摆出来。

### health：健康检查

```json
{"state": "warn", "detail": "PAT 快到期了（41 天）"}
```

`state` 三档：`ok`（不打扰人）、`warn`、`error`。warn/error 走通知：打包好的 Keyland.app 里是系统
通知，`keyland plugin health --notify` 这种命令行上是打印。同一条不刷屏 —— 去重键是
`插件 + 条目 + 档位 + detail`，detail 一变（新毛病、换说法）会再提醒一次。

健康检查**每个条目调一次**（`item` 里只有元数据：名字 / 种类 / 提示 / 到期，相不相关你自己判）。
不按 token 种类替你筛 —— 筛就得先解密看值，而自动路径（`jobs run`、`serve` 里的定时 tick）
**永远不递明文**：`needs_value` 的 health 钩子在自动路径上跳过并 warn 出"要手跑"，手跑才给值：

```
keyland plugin health --name GH --with-value
```

值递出去时审计里记的 actor 是 `plugin:health`，`keyland audit` 查得到哪条被看过。

## 命令

| 命令 | 干什么 |
|---|---|
| `keyland plugin ls` | 装了哪些、各管什么种类、能不能跑 |
| `keyland plugin check [NAME]` | 逐条验 manifest 与脚本形态，坏了报是哪条 |
| `keyland plugin steps [NAME] [--format F] [--reason R] [--with-value]` | 申请 / 续期的步骤；`keyland rotate` 撞到"只能对方签发"的种类时走的也是它 |
| `keyland plugin health [--name N] [--notify] [--with-value]` | 跑健康检查；不给 `--name` 就整库 |
| `keyland plugin call NAME HOOK [--name N] [--with-value] [--reason R]` | 直接调一个钩子，响应原样打出来（写插件调试用） |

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
# stdin 是请求 JSON；这里不需要它，说清楚去哪儿就行
cat >/dev/null
echo '{"steps":[
  {"kind":"open","label":"签一条 PAT（勾 repo 权限）","url":"https://github.com/settings/tokens"},
  {"kind":"run","label":"把粘贴板里那条验一下形状","command":"pbpaste | keyland set GH --stdin --format github-pat"},
  {"kind":"input","name":"GH"}
]}'
SH
cat > health.sh <<'SH'
#!/bin/sh
body=$(cat)
# 明文只在 --with-value 时才有；拿不到就别装作查过了
case "$body" in
  *'"value"'*) echo '{"state":"ok","detail":"手动检查：拿到值，形状过不过看 keyland set"}' ;;
  *) echo '{"state":"warn","detail":"要明文才能查（needs_value），手跑：keyland plugin health --name GH --with-value"}' ;;
esac
SH
chmod 755 install.sh health.sh

keyland plugin check github      # OK（…/plugins/github）
keyland plugin steps --format github-pat
keyland plugin health --notify
```

调试：`keyland plugin call github install` 打原始响应；开发期 `KEYLAND_PLUGIN_PATH=~/src/my-plugin-root`
指到你的工作目录；钩子的 stderr 会进报错话的尾巴，`timeout` 调短免得等。
