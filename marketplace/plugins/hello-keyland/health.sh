#!/bin/sh
# health 钩子：健康 / 到期检查。回 {"state":"ok|warn|error","detail":"…"}；
# warn/error 会进系统通知（按 detail 去重，同一条不刷屏）。
echo '{"state":"ok","detail":"hello-keyland 在跑（把 health.sh 换成真的检查）"}'
