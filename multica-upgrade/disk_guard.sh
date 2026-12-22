#!/usr/bin/env bash
# =============================================================================
# disk_guard.sh —— arm 根分区磁盘水位巡检（cron 定时）+ 超阈值自动清理/告警
#
# 背景（2026-12-22）：根分区 97G 被 Multica workspaces 卷的 cargo target 写满到 100%，
#   opencode 会话写入失败 → 所有 agent 任务连锁报错。
# 行为：
#   - 每次检查根分区使用率；< WARN_PCT（默认 85）直接退出；
#   - >= WARN_PCT：先自动清理（cleanup_workspaces.sh + docker builder prune +
#     journal vacuum + npm/apt cache），再看清理后水位；
#   - 清理后仍 >= WARN_PCT：写告警日志；若配置了 DISK_ALERT_WEBHOOK 则 POST {"text":...}。
#
# 用法：
#   bash disk_guard.sh                # 巡检 + 必要时清理/告警（crontab 调用）
#   bash disk_guard.sh --check        # 只检查不清理
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/disk-guard.log"
WARN_PCT="${WARN_PCT:-85}"
WEBHOOK="${DISK_ALERT_WEBHOOK:-}"
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; else SUDO=""; fi

log() { printf '[disk-guard %s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" 2>/dev/null || printf '[disk-guard] %s\n' "$*"; }

root_pct() { df --output=pcent / | tail -1 | tr -dc '0-9'; }

pct="$(root_pct)"
if [ "${pct}" -lt "${WARN_PCT}" ]; then
    log "根分区使用率 ${pct}%（阈值 ${WARN_PCT}%），正常"
    exit 0
fi

log "ALERT: 根分区使用率 ${pct}% >= 阈值 ${WARN_PCT}%"
if [ "${CHECK_ONLY}" = "1" ]; then
    log "--check 只读模式，不执行清理"
    exit 0
fi

log "开始自动清理：cargo target / docker builder / journal / npm / apt"
bash "${SCRIPT_DIR}/cleanup_workspaces.sh" || log "WARN: cleanup_workspaces.sh 失败"
${SUDO} docker builder prune -f >/dev/null 2>&1 || true
${SUDO} journalctl --vacuum-size=200M >/dev/null 2>&1 || true
if [ -d /root/.npm ]; then ${SUDO} npm cache clean --force >/dev/null 2>&1 || true; fi
${SUDO} apt-get clean >/dev/null 2>&1 || true

pct2="$(root_pct)"
log "清理后根分区使用率 ${pct2}%"
if [ "${pct2}" -ge "${WARN_PCT}" ]; then
    msg="arm 根分区磁盘使用率 ${pct2}%（阈值 ${WARN_PCT}%），自动清理后仍超阈值，请人工排查（df -h /）。"
    log "ALERT: ${msg}"
    if [ -n "${WEBHOOK}" ]; then
        curl -fsS -m 10 -H 'Content-Type: application/json' -d "{\"text\":\"${msg}\"}" "${WEBHOOK}" >/dev/null 2>&1 \
            || log "WARN: webhook 推送失败"
    fi
fi
