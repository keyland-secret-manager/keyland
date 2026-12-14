# github — GitHub PAT

keyland 插件：GitHub token 的**申请/续期**（`install`）与**过期检查**（`health`）。

装它：

```zsh
keyland plugin install github        # 从官方市场装（网页的插件 tab 也行）
keyland plugin check github
```

- `install.sh`：打开两条申请页（细粒度 PAT 推荐 / 经典 PAT）+ 要人把 token 贴回来。
- `health.sh`：拿 token 去问 `api.github.com/user`，**自己读过期还剩几天**：
  细粒度 PAT 的响应带 `github-authentication-token-expiration` 头（≤3 天 error、≤14 天 warn）；
  classic PAT 没有这个接口，如实说读不到，不猜。`401/403` = token 无效，直接 error。
  `needs_value: ["health"]` —— 明文只在显式 `--with-value` 时给它（自动 job 不递明文）。

想让别的应用也读得到过期：把 token 存成 `github-fine` 或 `github-pat` 种类，提示字段会带上指纹/过期。
