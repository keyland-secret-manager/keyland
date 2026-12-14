# hello-keyland

keyland 插件模版的活例子：三个钩子（`install` 申请步骤 / `health` 健康检查 / `generate` 生成方案）。

装它：

```zsh
keyland plugin install hello-keyland        # 从市场装（网页的插件区也行）
keyland plugin check hello-keyland          # 验一遍
```

改成自己的：

```zsh
keyland plugin init my-plugin               # 本地脚手架，形状和这份一样
```

- `plugin.json`：名字、管哪些 `formats`、钩子指向哪个脚本。
- 脚本都是**直接执行**的（记得 `#!/bin/sh`），上手前 `keyland plugin check`。
- 回包就三种形状：install → `{"steps":[…]}`；health → `{"state":"…","detail":"…"}`；generate → `{"value":"…"}`。
