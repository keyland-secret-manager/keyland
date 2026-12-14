---
layout: home
title: macOS 原生的 SSH 私钥 / token 保管器
hero:
  name: keyland
  text: 它自己就是自己的服务端
  tagline: 值加密存在本机 SQLite，主密钥进登录钥匙串，并直接充当 OpenSSH 的 agent —— 私钥永远不落盘。顺带实现了 Infisical 的只读 wire 接口。
  image:
    src: /icon-full.svg
    alt: keyland
  actions:
    - theme: brand
      text: 开始用
      link: /getting-started
    - theme: alt
      text: 命令参考
      link: /cli
    - theme: alt
      text: 它防什么、不防什么
      link: /security-model
    - theme: alt
      text: 源码（MIT）
      link: https://github.com/keyland-secret-manager/keyland
features:
  - title: agent 协议面
    details: 'ssh.sock 上说 OpenSSH agent 协议，ssh / git / IDE 直接连。签名在进程内做，私钥不写盘。'
  - title: 只读 HTTP 面
    details: '127.0.0.1 随机端口 + bearer；Infisical 只读 wire 接口，官方 CLI 加 --domain 就能读本机库。'
  - title: 存储面
    details: 'vault.db + 登录钥匙串。每项一把 DEK、两层 AES-256-GCM；库里只有密文。'
  - title: 菜单栏
    details: '列表 / 搜索 / 点一行复制 / 通知检测 / 有新版提示。要不要图标、要不要往 iCloud 放，都是一条 config。'
  - title: 备份与同步
    details: '.klb 加密快照；sync push/pull 以备份为单位进 iCloud，冲突本地赢；口令可托管钥匙串。'
  - title: 插件与 MCP
    details: '申请/续期步骤与健康检查挂外部脚本；库挂成 MCP 服务，14 个工具默认没有明文出口。'
---

一个 `.app` 就是全部装法（CLI 是它里面那份二进制）—— [开始用](/getting-started)。
