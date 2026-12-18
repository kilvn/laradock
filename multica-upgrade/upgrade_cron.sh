#!/usr/bin/env bash
# =============================================================================
# upgrade_cron.sh —— Multica 蓝绿升级每日巡检（调度层，不直接改 vhost）
#
# crontab（2026-12-14 核对根 crontab 实际为每天 04:10，原注释 0 4 有误已更正）：
#   10 4 * * * cd /www/laradock/multica-upgrade && IDLE_WAIT=60 ./upgrade_cron.sh >> upgrade-cron.log 2>&1
#
# 前置条件：
#   1) env.sh 已填真实值，尤其是 TARGET_IMAGE_TAG / SQL_ACTIVE_RUNS / SQL_RUNTIME_STATUS /
#      DATABASE_URL（或 BACKEND_CONTAINER）/ NGINX_CONTAINER / IDLE_WEB_UPSTREAM；
#   2) 宿主机可访问镜像仓库（docker pull）且有 flock/docker/psql 或 mysql 客户端；
#   3) 三道人工 gate（migration/schema/DB 备份）已由维护人确认。
#
# 巡检逻辑（唯一模式，无参数或 --poll）：
#   docker pull 目标 tag -> 比对本地镜像 ID 与 .last-image-fp；无变化空跑退出。
#   有变化且活跃 run=0（或 IDLE_WAIT 秒内排空）才调用 upgrade.sh；
#   活跃 run 查询失败/未配置 SQL 时保守跳过，不在未知任务数时切流。
#   调用 upgrade.sh 时传 INHERIT_LOCK=1，复用本脚本已持有的 flock，避免重复加锁误判。
#   upgrade.sh 的 P6 排空（drain.sh drain_old --stop）保持不变，drain 自适应等待不受影响。
#
# 并发闸：与主升级共用 LOCK_FILE 的 flock -n；拿不到锁直接跳过本轮（退出码 0）。
# 验证命令：
#   bash -n upgrade_cron.sh
#   IDLE_WAIT=60 ./upgrade_cron.sh          # 无新镜像时应打印“空跑退出”
#   flock -n /www/laradock/multica-upgrade/.upgrade.lock -c 'sleep 30' &  # 另开终端占锁
#   IDLE_WAIT=60 ./upgrade_cron.sh          # 应打印“本轮跳过”
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/db_common.sh"

IDLE_WAIT="${IDLE_WAIT:-60}"

# 日志写到 stderr，避免被 $(...) 捕获；crontab 用 2>&1 重定向到同一日志。
log() {
    printf '[cron %s] %s\n' "$(date '+%F %T')" "$*" | tee -a "${CRON_LOG_FILE}" >&2 || printf '[cron] %s\n' "$*" >&2
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || { log "缺少 flock，跳过本轮（无并发闸不运行）"; exit 0; }
    exec 9>"${LOCK_FILE}" || { log "无法打开锁文件 ${LOCK_FILE}，跳过本轮"; exit 0; }
    flock -n 9 || { log "已有升级持有锁 ${LOCK_FILE}，本轮跳过"; exit 0; }
}

current_image_id() {
    [ -n "${TARGET_IMAGE_TAG:-}" ] && [ -n "${BACKEND_IMAGE_TAG:-}" ] || { log "WARN: 镜像 tag 未配置，本轮空跑"; return 1; }
    command -v docker >/dev/null 2>&1 || { log "WARN: docker 不可用，本轮空跑"; return 1; }
    docker pull "${TARGET_IMAGE_TAG}" >/dev/null 2>&1 || { log "WARN: docker pull ${TARGET_IMAGE_TAG} 失败，本轮空跑"; return 1; }
    docker pull "${BACKEND_IMAGE_TAG}" >/dev/null 2>&1 || { log "WARN: docker pull ${BACKEND_IMAGE_TAG} 失败，本轮空跑"; return 1; }
    local web backend
    web="$(docker inspect -f '{{.Id}}' "${TARGET_IMAGE_TAG}" 2>/dev/null || true)"
    backend="$(docker inspect -f '{{.Id}}' "${BACKEND_IMAGE_TAG}" 2>/dev/null || true)"
    [ -n "${web}" ] && [ -n "${backend}" ] || { log "WARN: 无法读取镜像 ID（web/backend），本轮空跑"; return 1; }
    # 双镜像指纹：web:backend，与 upgrade.sh target_image_id 完全一致；
    # 任一镜像更新都会触发升级，修复原方案只盯 web、backend 静默漏升的缺陷。
    printf '%s:%s' "${web}" "${backend}"
}

wait_idle() {
    local deadline=$(( $(date +%s) + IDLE_WAIT )) runs
    if ! db_config_ok; then
        log "WARN: DATABASE_URL/SQL_ACTIVE_RUNS 未配置，无法确认活跃 run，本轮跳过切流"
        return 1
    fi
    while :; do
        runs="$(get_active_runs 2>/dev/null)" || { log "WARN: 活跃 run 查询失败，本轮跳过切流"; return 1; }
        case "${runs}" in
            -1) log "WARN: 活跃 run 查询失败，本轮跳过切流"; return 1 ;;
            *)  log "活跃 run 数=${runs}" ;;
        esac
        [ "${runs}" -eq 0 ] && return 0
        if [ "$(date +%s)" -ge "${deadline}" ]; then
            log "WARN: 等待 ${IDLE_WAIT}s 后仍有 ${runs} 个活跃 run，本轮跳过切流"
            return 1
        fi
        sleep "${DRAIN_POLL}"
    done
}

poll() {
    local id last
    id="$(current_image_id)" || return 0
    last="$(cat "${LAST_IMAGE_FILE}" 2>/dev/null || true)"
    if [ "${id}" = "${last}" ]; then
        log "镜像 ID 未变化（${id}），空跑退出"
        return 0
    fi
    log "发现新镜像 ID=${id}（上次=${last:-无}）"
    wait_idle || return 0
    log "空闲确认通过，调用 upgrade.sh（复用本轮 flock）"
    if INHERIT_LOCK=1 bash "${SCRIPT_DIR}/upgrade.sh" all; then
        printf '%s\n' "${id}" > "${LAST_IMAGE_FILE}"
        log "升级成功，已记录镜像指纹 ${id}"
        return 0
    fi
    log "ERROR: upgrade.sh 失败，未更新镜像指纹（次日 4:00 巡检可重试，失败退避由 upgrade.sh 控制）"
    return 1
}

main() {
    if [ $# -gt 0 ] && [ "${1}" != "--poll" ]; then
        printf '[cron ERROR] 未知参数：%s（每日巡检只接受无参数或 --poll）\n' "${1}" >&2
        exit 1
    fi
    acquire_lock
    poll
}

main "$@"
