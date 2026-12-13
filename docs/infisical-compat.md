# 与官方 infisical CLI 的兼容面

keyland 实现了 Infisical 服务端的一小部分**只读** wire 接口，官方 CLI 加 `--domain` 就能读本机库。形状是抓包得来的（`spikes/s10/captured/`，凭据是假值），不是照文档猜的。

## 能用的

```zsh
keyland serve &
eval "$(keyland url --print-env)"      # export INFISICAL_URL_NO_UPDATE 与 INFISICAL_TOKEN

infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev -- printenv GITHUB_TOKEN
infisical secrets-manager secrets get GITHUB_TOKEN --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev
infisical secrets-manager projects get --domain=$INFISICAL_URL_NO_UPDATE --projectId=work
infisical secrets-manager environments get --domain=$INFISICAL_URL_NO_UPDATE --projectId=work
```

| 端点 | 谁在用 | keyland 的实现 |
|---|---|---|
| `GET /api/v4/secrets` | `export`（json/dotenv/yaml）、`get`、`run` | `{"secrets":[{"secretKey":K,"secretValue":V}]}` |
| `POST /api/v1/auth/universal-auth/login` | login / token 交换 | 回 keyland 的 bearer |
| `GET /api/v1/identities/details` | `login status` | bearer 的身份摘要 |
| `GET /api/v1/projects/<id>` | `projects get`、`environments get` | `{id,name,slug,environments:[…]}` |

## 不能用的（而且修不了）

**没有写端点**：`secrets set/unset` 失败是故意的 —— 一台别人能用 HTTP 改你私钥库的机器不算更安全，写走 `keyland add/rm`。

| 命令 | 为什么结构上做不到 |
|---|---|
| `infisical init`、`login --method=user` | 云端 SaaS 的浏览器登录流 |
| `org list`、`service-token create` | 没有组织/管理面概念 |
| `infisical agent` | 地址**硬编码** `app.infisical.com`，`--domain`/环境变量/配置文件都改不动 —— 这正是 keyland 自己做 agent 的原因 |

## 省坑细节

- 0.45.19 的命令名带 `secrets-manager`；`--format` 是格式，**`-o` 是输出文件名**。
- token 认证就是 `Authorization: Bearer`，`INFISICAL_TOKEN` 直接给 bearer，不必先 `login`。
- **每条命令显式带 `--domain`**：`INFISICAL_URL_NO_UPDATE` 只对一部分子命令生效，不带 `--domain` 会退回配置文件里的域名。
- `--projectId` 认裸 id、裸 slug、`slug/<slug>` 三种寻址（`--projectId=work` 和 `--projectId=5b2954fa-…` 都行）。
- 认证失败一律 `401`；项目不存在回 `{"error":"SecretPathNotFound", …}`（码的语义不严格，官方 CLI 不看这个字段）。
- HTTP 面只绑 `127.0.0.1`、随机端口、必须带 bearer；明文出口在这条面 404（同机读明文走 `agent.sock`）。
