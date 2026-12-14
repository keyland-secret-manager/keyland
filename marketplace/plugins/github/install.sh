#!/bin/sh
# install 钩子：GitHub token 的申请 / 续期步骤。回 {"steps":[…]}。
# 两条路都给：经典 PAT 简单直接；细粒度 PAT 更安全，而且**过期时间读得到**（health 钩子靠它）。
cat >/dev/null
echo '{"steps":[
  {"kind":"note","label":"推荐细粒度 PAT —— 过期时间能自动读（classic 读不到）"},
  {"kind":"open","url":"https://github.com/settings/personal-access-tokens/new","label":"细粒度 PAT 申请页（推荐）"},
  {"kind":"open","url":"https://github.com/settings/tokens","label":"经典 PAT 申请页"},
  {"kind":"input","label":"造好把 token 贴回来（printf %s \"ghp_…\" | keyland set NAME --stdin）"}
]}'
