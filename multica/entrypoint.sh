#!/bin/sh
set -e

# server / web 地址由 compose 注入；PAT 只走 stdin，不落命令行、不进 git。
if [ -n "$MULTICA_SERVER_URL" ]; then
  multica config set server_url "$MULTICA_SERVER_URL"
fi
if [ -n "$MULTICA_APP_URL" ]; then
  multica config set app_url "$MULTICA_APP_URL"
fi

# 登录用 mul_... PAT（不是运行期的 mat_ token）。
if [ -n "$MULTICA_PAT" ]; then
  printf '%s' "$MULTICA_PAT" | multica --profile container login --token
fi

if [ -n "$MULTICA_WORKSPACE_NAME" ]; then
  multica --profile container workspace switch "$MULTICA_WORKSPACE_NAME"
fi

# 严禁设 MULTICA_DAEMON_PORT；健康端口由 --profile container 自动偏移。
exec multica --profile container daemon start --foreground --no-auto-update
