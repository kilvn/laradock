#!/usr/bin/env bash
# =============================================================================
# slots.sh —— 蓝绿栈角色解析（由 env.sh 末尾 source，勿单独执行）
#
# 作用：把 primary/secondary 两套物理栈参数，按 .active-slot 标志映射为
#   ACTIVE_*/IDLE_* 变量。标志文件只有一个词：primary 或 secondary。
#   翻转这一个词 == 完成"升级成功后自动对调"，幂等、可回退、无遗漏风险。
#
# 为什么要这个文件（2026-12-14 修复）：
#   原 env.sh 把 ACTIVE=主栈 / IDLE=peer 硬编码，但 2026-12-14 升级切流后
#   vhost 实际指向 peer（=当时的 IDLE），名义与实际相反；upgrade.sh 的 P4
#   switch.sh to_idle 硬校验"vhost 必须全指向 ACTIVE"，于是下次升级必然
#   die→recover→停掉承载流量的 peer 栈 → 全站 502。改由本文件按标志解析，
#   标志设为当前真实承载栈 secondary，名义追上实际。
#
# 物理参数（现场实测，勿凭惯例改）：
#   primary   = 主栈 laradock     web 127.0.0.1:13000 / backend :18080
#   secondary = peer 栈 laradock-peer web 127.0.0.1:13001 / backend :18081
# 两个栈共用 backend 网络 laradock_backend、同一个 PostgreSQL 库。
# =============================================================================

_SLOTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SLOT_FILE="${_SLOTS_DIR}/.active-slot"

# ---- primary（主栈 laradock）----
P_WEB_UPSTREAM="http://multica-web:3000"
P_STACK="laradock"
P_WEB_CONTAINER="laradock-multica-web-1"
P_BACKEND_CONTAINER="laradock-multica-backend-1"
P_DAEMON_CONTAINER="laradock-multica-daemon-1"
P_WEB_PORT="13000"
P_BACKEND_PORT="18080"
P_COMPOSE="/www/laradock/docker-compose.yml"

# ---- secondary（peer 栈 laradock-peer）----
S_WEB_UPSTREAM="http://multica-web-peer:3000"
S_STACK="laradock-peer"
S_WEB_CONTAINER="laradock-peer-multica-web-1"
S_BACKEND_CONTAINER="laradock-peer-multica-backend-1"
S_DAEMON_CONTAINER="laradock-peer-multica-daemon-1"
S_WEB_PORT="13001"
S_BACKEND_PORT="18081"
S_COMPOSE="/www/laradock/docker-compose.peer.yml"

ACTIVE_SLOT="$(tr -d '[:space:]' < "${SLOT_FILE}" 2>/dev/null || true)"
case "${ACTIVE_SLOT}" in
    primary)
        ACTIVE_WEB_UPSTREAM="${P_WEB_UPSTREAM}"
        IDLE_WEB_UPSTREAM="${S_WEB_UPSTREAM}"
        ACTIVE_STACK="${P_STACK}"
        IDLE_STACK="${S_STACK}"
        WEB_CONTAINER="${P_WEB_CONTAINER}"
        BACKEND_CONTAINER="${P_BACKEND_CONTAINER}"
        DAEMON_CONTAINER="${P_DAEMON_CONTAINER}"
        IDLE_WEB_CONTAINER="${S_WEB_CONTAINER}"
        IDLE_BACKEND_CONTAINER="${S_BACKEND_CONTAINER}"
        IDLE_DAEMON_CONTAINER="${S_DAEMON_CONTAINER}"
        IDLE_WEB_PORT="${S_WEB_PORT}"
        IDLE_BACKEND_PORT="${S_BACKEND_PORT}"
        COMPOSE_FILE_ACTIVE="${P_COMPOSE}"
        COMPOSE_FILE_IDLE="${S_COMPOSE}"
        ;;
    secondary)
        ACTIVE_WEB_UPSTREAM="${S_WEB_UPSTREAM}"
        IDLE_WEB_UPSTREAM="${P_WEB_UPSTREAM}"
        ACTIVE_STACK="${S_STACK}"
        IDLE_STACK="${P_STACK}"
        WEB_CONTAINER="${S_WEB_CONTAINER}"
        BACKEND_CONTAINER="${S_BACKEND_CONTAINER}"
        DAEMON_CONTAINER="${S_DAEMON_CONTAINER}"
        IDLE_WEB_CONTAINER="${P_WEB_CONTAINER}"
        IDLE_BACKEND_CONTAINER="${P_BACKEND_CONTAINER}"
        IDLE_DAEMON_CONTAINER="${P_DAEMON_CONTAINER}"
        IDLE_WEB_PORT="${P_WEB_PORT}"
        IDLE_BACKEND_PORT="${P_BACKEND_PORT}"
        COMPOSE_FILE_ACTIVE="${S_COMPOSE}"
        COMPOSE_FILE_IDLE="${P_COMPOSE}"
        ;;
    *)
        printf '[slots ERROR] .active-slot 缺失或非法（值=%s），只接受 primary/secondary，拒绝执行\n' "${ACTIVE_SLOT:-空}" >&2
        return 1 2>/dev/null || exit 1
        ;;
esac

# 兼容原脚本变量名：OLD=当前承载栈 daemon（下轮退役），NEW=idle 栈 daemon（下轮升级新 runtime）
OLD_DAEMON_CONTAINER="${DAEMON_CONTAINER}"
NEW_DAEMON_CONTAINER="${IDLE_DAEMON_CONTAINER}"
