# 推广素材

给 keyland 打卡用的图与文案。四张 3:4 卡按 guizang 社交卡的 Swiss 版式出的，随便取用（MIT）；改了文案重出图只要一条命令，见文末。

## 四张卡

| | 说什么 |
|---|---|
| ![封面：把 ~/.ssh 清空](promo-cards/output/xhs-01.png) | **封面**：一句主张 + 以前 / 现在对比 |
| ![六件事，一个 .app](promo-cards/output/xhs-02.png) | **能力**：agent / 只读 API / 菜单栏 / 加密 / 备份同步 / 插件 MCP |
| ![防什么，不防什么](promo-cards/output/xhs-03.png) | **安全**：三个真数字 + 一张诚实卡（防文件外流，不防同 uid） |
| ![三行装好](promo-cards/output/xhs-04.png) | **装法**：三行命令 + 备份 / 自启 / ssh 三步 |

## 文案（可直接发）

**标题**：把 ~/.ssh 清空：一个自己当 ssh agent 的 macOS 密钥库

**正文**：

> SSH 私钥和 token 就别散在磁盘上了。keyland 把值加密存在本机 SQLite，主密钥进登录钥匙串，然后自己当 OpenSSH 的 agent —— `SSH_AUTH_SOCK` 指过来，签名走 socket，私钥永远不落盘。
>
> 顺手把 Infisical 的只读接口也实现了：官方 CLI 加个 `--domain` 就能读本机库。菜单栏一行一条，点一下复制；备份是加密快照，push/pull 进 iCloud 就是多设备同步。
>
> 边界也写在明面上：防文件外流，不防"这台机器已经被控制"；未签名未公证（等 Developer ID）。零第三方依赖，MIT。

**话题**：`#macOS` `#SSH` `#密钥管理` `#开源` `#效率工具`

## 重出图

图的源是 `promo-cards/index.html`（四帧的正文在 `promo-cards/frames.html`，改它就行）。出图：

```sh
node ~/.omp/agent/skills/guizang-social-card-skill/scripts/render.mjs docs/promo-cards
# 产物落在 docs/promo-cards/output/xhs-0{1..4}.png（1080×1440）
```
