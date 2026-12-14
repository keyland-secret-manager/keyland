# 快速开始

下面的输出都是真跑出来的（macOS 27.2.1 / OpenSSH_10.5p1）；UUID、端口、时间戳每台机器不一样。

## 装

[Releases](https://github.com/keyland-secret-manager/keyland/releases) 上就一个 `.app`，CLI 是它里面那份二进制：

```zsh
mkdir -p ~/Applications && ditto -x -k Keyland-<版本>.app.zip ~/Applications
xattr -dr com.apple.quarantine ~/Applications/Keyland.app   # ad-hoc 签名、没公证
~/Applications/Keyland.app/Contents/MacOS/keyland link      # 软链到 ~/.local/bin/keyland
```

源码构建：

```zsh
git clone https://github.com/keyland-secret-manager/keyland && cd keyland
swift build -c release
mkdir -p ~/bin && cp .build/release/keyland ~/bin/keyland
keyland version                    # keyland 0.3.11 (schema 1)
```

macOS 14+，没有 brew formula。没签名没公证 ⇒ 每次重新编译钥匙串都会重新弹一次授权（[security-model.md](security-model.md) 的「编译与签名」有处置办法）。

**双击没反应？** 两件事：下载的包带着 `com.apple.quarantine`（上面第二行解的就是它，不解 Gatekeeper 会拦）；以及**第一次点开时 app 会弹窗问"现在建库"**（0.3.1 起 —— 更早的版本在这一步会静默退出：Finder 双击的 stderr 是 `/dev/null`，报错没人看得见。终端跑一次 `…/Contents/MacOS/keyland init` 再双击就好）。另外图标在右上角菜单栏，刘海屏上图标多了会被挤进 `«` 后面。

**`keyland` 命令不用手动装**：app 起来会自己把命令链进 PATH（`/usr/local/bin`，不行就 `~/.local/bin` 并往 `~/.zshrc` 幂等补一行）—— 菜单里有问题才会多出「把 keyland 加进 PATH…」那行。没生效就新开个终端。

## 建库

```
$ keyland init
数据目录 /Users/wuyiwei/Library/Application Support/keyland
库      /Users/wuyiwei/Library/Application Support/keyland/vault.db
KEK     Keychain com.keyland.kek/kek@/Users/wuyiwei/Library/Application Support/keyland
bearer  Keychain com.keyland.api/bearer@/Users/wuyiwei/Library/Application Support/keyland（HTTP 面的凭据，keyland token 看）
install 90a3536e-ef9a-4565-a42e-523c88f7bda6
下一步：printf 'ghp_xxx' | keyland add GITHUB_TOKEN --stdin；keyland serve
```

目录 `0700`，`vault.db` / `-wal` / `-shm` 一律 `0600`；32 B 的 KEK 进钥匙串后不出进程。`keyland status` 只读，没建库不会顺手建。

## 存 token

```
$ keyland project add work --name 工作
$ printf 'ghp_demo_1122334455667788' | keyland add GITHUB_TOKEN --stdin --project work --expires 2027-03-01
已存 work/dev/token/GITHUB_TOKEN v1（25 B）
```

- 值来源三种：`--stdin` / `--value-from-file PATH` / `--value-from-env VAR`。**别写进命令行参数**（`ps` 和 shell 历史都留着）。
- `--expires` 按本机时区零点算。自家的 key 可以现造：`keyland add API_KEY --format hex32`（值不进 argv 也不打屏）。粘来的加 `--format` 校验形状，少几位当场报。哪些能造、哪些只能校验：`keyland gen ls`。
- `keyland ls` 不解密（只有指纹/字节数）；`keyland get X` 往 stdout 写原样字节。

## SSH 私钥

```
$ keyland add id_work --kind ssh_key --value-from-file /tmp/kl-guide/id_work --project work
私钥：ssh-ed25519 openssh SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
已存 work/dev/ssh_key/id_work v1（399 B）

$ keyland verify ssh --name id_work --project work --pub id_work.pub
库里记的指纹   SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
库里字节推的    SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
OpenSSH 算的    SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
一致 ✓
```

存完用 `verify ssh` 对一遍指纹（三方一致才算真存对）。带口令的私钥推不出公钥指纹，先 `keyland unlock NAME` 才能签（[ssh-agent.md](ssh-agent.md)）。

## 当 ssh agent

```zsh
keyland serve &                          # 前台常驻；开机自启换成 keyland agent install
eval "$(keyland ssh-sock --print-env)"   # 设 SSH_AUTH_SOCK
ssh-add -l                               # 256 SHA256:lYQy… keyland:work/dev/id_work (ED25519)
ssh -T git@github.com
```

`keyland status` 三条面一起报（agent / ssh / 身份表）；每次签名留一行审计：

```
$ keyland audit --limit 2
WHEN                 ACTOR       ACTION  PROJECT  ITEM     KIND     OK  DETAIL
2026-12-10 09:28:30  cli:uid501  verify  work     id_work  ssh_key  y   指纹一致 SHA256:lYQy…
2026-12-10 09:28:30  cli:uid501  reveal  work     id_work  ssh_key  y   env=dev v1 bytes=399
```

## 官方 infisical CLI 读它

```zsh
eval "$(keyland url --print-env)"     # 打两行 export，直接 eval
infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev -- printenv GITHUB_TOKEN
```

哪些命令永远用不了：[infisical-compat.md](infisical-compat.md)。

## .app：真通知要它

到期提醒在裸二进制里只能进日志 —— `UNUserNotificationCenter` 硬要 bundle id。打包不改代码，只是让它跑在有身份的地方：

```zsh
Scripts/build-app.sh                  # dist/Keyland.app：构建 + plist + 图标 + ad-hoc 签名 + 注册
open dist/Keyland.app                 # 双击 = 起 agent + 起菜单栏
dist/Keyland.app/Contents/MacOS/keyland ui notify   # 通知通不通、授权停在哪一格
```

三个坑（都踩过）：

1. **打完要注册**（脚本已做 `lsregister -f`；app 挪过位置要再来一次），否则通知授权框都不弹。
2. **授权只有一次**：点了不允许只能去 系统设置 › 通知 › keyland 开回来。菜单里有一行**通知检测**（允许 / 被关 / 没问过 / 没打包），发不出去时 `agent.log` 会留「本来要发：…」。
3. **ad-hoc 签名重编译就变**，钥匙串重新弹授权 —— 等 Developer ID 才消失。

开机自启（无菜单栏、进程仍在 bundle 里 ⇒ 通知是真的）：

```zsh
keyland agent install --executable "$PWD/dist/Keyland.app/Contents/MacOS/keyland"
```

`open` 的那份和 launchd 的那份只能活一个（数据目录锁独占，第二个明确报错）。菜单栏要不要随你：`keyland config menu-bar off`。

## 备份与换机器

```console
$ printf 'correct-horse-battery-staple-9K' | keyland backup --stdin
备份 2 条 → …/backups/keyland-20261211T082853Z-255f5ca8.klb(353 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令也托管了:… → Keychain com.keyland.recovery/…（不进 iCloud ⇒ 换机器还是得靠口令本身）
本地留 14 份,这次清掉 0 份最旧的
```

- 口令少于 20 字符直接拒（备份是能被拷走慢慢试的东西）；懒得想用 `--gen-passphrase`。
- **托管 = 同机恢复不再问口令**（`--no-keychain` 关掉，`--icloud-sync` 才跟着换机器）。看/删：`keyland recovery` / `recovery rm NAME`。
- 换机器：新机先 `init`，拷 `.klb` 过去，**先 `--dry-run`**：

```console
$ keyland restore keyland-20261211T100155Z-9d65543b.klb --dry-run
口令（不回显）：
这份备份来自另一次装机(install 9d65543b),恢复就是把那边的条目搬进这个库
试演(库没动):备份 2 条 → 写入 2,跳过 0,冲突 0
```

同名条目默认不覆盖（记冲突、本地赢）；`--replace` 清空重建要额外 `--yes`；动手前都自动留 `pre-restore-*.klb`。格式与"什么情况下解不开"：[backup.md](backup.md)。多台机器来回推：`keyland sync push / pull`（[cli.md](cli.md)）。

**钥匙串被重置或库坏了，口令那份 `.klb` 照样解得开**（它不依赖 KEK）—— 这正是备份的意义；`--from-kek` 那种反而救不了。

## 试用与卸载

```zsh
KEYLAND_HOME=$HOME/tmp/keyland-try keyland init    # 换目录试：钥匙串账号跟着变，主密钥不共用

keyland agent uninstall
rm -rf "$HOME/Library/Application Support/keyland"
security delete-generic-password -s com.keyland.kek -a "kek@$HOME/Library/Application Support/keyland"
security delete-generic-password -s com.keyland.api -a "bearer@$HOME/Library/Application Support/keyland"
```

**钥匙串里那两条要单独删**（库删了 KEK 还在没用；反过来也一样）。
