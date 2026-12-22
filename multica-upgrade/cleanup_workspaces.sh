#!/usr/bin/env bash
# =============================================================================
# cleanup_workspaces.sh —— 清理 Multica workspaces 卷内 cargo target 构建产物
#
# 背景（2026-12-22）：arm 根分区 97G 被两个 workspaces 卷写满（cargo target 约 38.7G），
#   磁盘 100% → opencode session/prompt 写失败 → 所有 agent 任务连锁报错。
#   本脚本由 crontab 定期执行：删除已完成/非活跃任务的 cargo target 目录（纯构建缓存，
#   可重新编译，不含源码与交付物），跳过 running/queued 任务的工作目录。
#
# 安全边界：
#   - 只删名为 target 且带 cargo 标记（CACHEDIR.TAG 或 .rustc_info.json）的目录；
#   - 跳过 agent_task_queue 中 status in ('running','queued') 的 work_dir；
#   - 不删源码、不删交付物、不删 git 目录、不删 DB 数据；
#   - DB 不可用时直接退出（保守，不做任何删除）。
#
# 用法：
#   bash cleanup_workspaces.sh --dry-run   # 只统计不删除
#   bash cleanup_workspaces.sh             # 清理（crontab 调用）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/cleanup-workspaces.log"
PG_CONTAINER="${PG_CONTAINER:-laradock-postgres-1}"
VOLUMES=(laradock_multica_workspaces laradock-peer_laradock_peer_workspaces)
WORKDIR_PREFIX="/home/multica/multica_workspaces_container/"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; else SUDO=""; fi

log() { printf '[cleanup %s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" 2>/dev/null || printf '[cleanup] %s\n' "$*"; }

# 1) 收集 running/queued 任务的 work_dir（跳过，不能删正在跑的任务）
if ! ${SUDO} docker inspect "${PG_CONTAINER}" >/dev/null 2>&1; then
    log "WARN: DB 容器 ${PG_CONTAINER} 不可用，保守退出（不做任何删除）"
    exit 0
fi
SKIP_DIRS="$(${SUDO} docker exec "${PG_CONTAINER}" psql -U multica -d multica -tAc \
    "select distinct work_dir from agent_task_queue where status in ('running','queued') and work_dir is not null and work_dir <> ''" 2>/dev/null || true)"

# work_dir 相对卷内路径（去掉容器内前缀），用于和卷内相对路径精确比对
is_skip() {
    local rel="$1" w
    while IFS= read -r w; do
        [ -n "$w" ] || continue
        w="${w#"${WORKDIR_PREFIX}"}"
        [ "${w}" = "${rel}" ] && return 0
    done <<< "${SKIP_DIRS}"
    return 1
}

DELETED=0
FREED_KB=0
SKIPPED=0
for vol in "${VOLUMES[@]}"; do
    mp="$(${SUDO} docker volume inspect -f '{{.Mountpoint}}' "${vol}" 2>/dev/null || true)"
    if [ -z "${mp}" ] || [ ! -d "${mp}" ]; then
        log "WARN: 卷 ${vol} 无挂载点，跳过"
        continue
    fi
    while IFS= read -r wd; do
        [ -n "${wd}" ] || continue
        rel="${wd#"${mp}/"}"
        if is_skip "${rel}"; then
            SKIPPED=$((SKIPPED+1))
            log "跳过 running/queued 任务：${rel}"
            continue
        fi
        while IFS= read -r tdir; do
            [ -n "${tdir}" ] || continue
            # 只删带 cargo 标记的 target（纯构建缓存），避免误删同名源码目录
            if [ -f "${tdir}/CACHEDIR.TAG" ] || [ -f "${tdir}/.rustc_info.json" ]; then
                sz="$(du -sk "${tdir}" 2>/dev/null | awk '{print $1}' || echo 0)"
                if [ "${DRY_RUN}" = "1" ]; then
                    log "DRY-RUN 将删除 ${tdir} (${sz}KB)"
                else
                    rm -rf "${tdir}" && log "已删除 ${tdir} (${sz}KB)"
                fi
                DELETED=$((DELETED+1))
                FREED_KB=$((FREED_KB + sz))
            fi
        done < <(find "${wd}" -maxdepth 6 -type d -name target -prune 2>/dev/null || true)
    done < <(find "${mp}" -maxdepth 3 -type d -name workdir 2>/dev/null || true)
done
log "完成：删除 ${DELETED} 个 target 目录，释放 $((FREED_KB / 1024)) MB，跳过 ${SKIPPED} 个活跃 workdir（dry_run=${DRY_RUN}）"
