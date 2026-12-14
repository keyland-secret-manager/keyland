#!/bin/sh
# health 钩子：拿 token 去问 GitHub，自己读过期还剩多久。回 {"state":"ok|warn|error","detail":"…"}。
#
# 过期从哪来：细粒度 PAT 的 API 响应带 `github-authentication-token-expiration` 头；
# classic PAT **没有**这个接口（github/community#211988），读不到就如实说，不猜。
# 还有个坑（google/go-github#3708）：这个头有段时间会回"当前时间"而不是真过期 ——
# 落进 ±60 秒的窗口就当可疑，报 warn 让人去网页看，别红着脸报"已过期"。
#
# 跑在插件运行器里：请求 JSON 从 stdin 进，token 明文只在 needs_value 声明 + 人显式给了才出现。

body=$(cat)
token=$(printf '%s' "$body" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("value") or "")
except Exception: print("")' 2>/dev/null)
if [ -z "$token" ]; then
  echo '{"state":"warn","detail":"拿不到 token 明文，查不了过期（手跑：keyland plugin health --name NAME --with-value）"}'
  exit 0
fi

api="${KEYLAND_GITHUB_API:-https://api.github.com}"
hdrs=$(curl -sS -m 15 -D - -o /dev/null \
  -H "Authorization: Bearer $token" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "$api/user" 2>/dev/null)
status=$(printf '%s' "$hdrs" | head -1 | awk '{print $2}')

case "$status" in
  401|403)
    echo '{"state":"error","detail":"GitHub 说 token 无效或没权限（HTTP '"$status"'）—— 要么被吊销了要么 scopes 不够"}'
    exit 0 ;;
  200) ;;
  *)
    echo '{"state":"warn","detail":"问 GitHub 没问成（HTTP '"${status:-无响应}"'）"}'
    exit 0 ;;
esac

exp=$(printf '%s' "$hdrs" | grep -i '^github-authentication-token-expiration:' \
      | sed 's/^[^:]*: *//' | tr -d '\r' | head -1)
if [ -z "$exp" ]; then
  echo '{"state":"ok","detail":"token 活着；过期读不到 —— classic PAT 不给接口（细粒度 PAT 才有）。要不换 https://github.com/settings/personal-access-tokens/new 造一条"}'
  exit 0
fi

# 时间归一：+05:00 → +0500、Z → +0000，BSD date 的 %z 只认前者
exp_norm=$(printf '%s' "$exp" | sed 's/\([+-][0-9][0-9]\):/\1/; s/Z$/+0000/')
exp_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%S%z" "$exp_norm" +%s 2>/dev/null)
if [ -z "$exp_epoch" ]; then
  echo '{"state":"warn","detail":"过期时间看不懂：'"$exp"'"}'
  exit 0
fi

now=$(date +%s)
if [ "$exp_epoch" -ge "$((now - 60))" ] && [ "$exp_epoch" -le "$((now + 60))" ]; then
  echo '{"state":"warn","detail":"GitHub 回的过期时间可疑（≈当前时间，见 go-github#3708）—— 去 https://github.com/settings/tokens 看一眼真日期"}'
  exit 0
fi

days=$(( (exp_epoch - now) / 86400 ))
if [ "$exp_epoch" -le "$now" ]; then
  echo '{"state":"error","detail":"token 已经过期（'"$exp"'）—— 走 install 申请条新的"}'
elif [ "$days" -le 3 ]; then
  echo '{"state":"error","detail":"token 只剩 '"$days"' 天过期（'"$exp"'）—— 尽快续"}'
elif [ "$days" -le 14 ]; then
  echo '{"state":"warn","detail":"token 还有 '"$days"' 天过期（'"$exp"'）"}'
else
  echo '{"state":"ok","detail":"token 还有 '"$days"' 天过期（'"$exp"'）"}'
fi
