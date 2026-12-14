#!/bin/sh
# generate 钩子：生成方案。回 {"value":"…"} —— 网页/CLI 造 token 的下拉里按 format 选到它。
# 这里的例子是"hello-<时间戳>"，换成你自己的生成规则。
echo '{"value":"hello-'"$(date +%s)"'"}'
