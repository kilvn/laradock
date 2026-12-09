#!/usr/bin/env bash
# =============================================================================
# upgrade.sh —— Multica 四服务蓝绿升级主入口（编排，不直接改 vhost）
#
# 前置条件（维护人必须手工完成，脚本不替代）：
#   1) cp env.sh.example -> env.sh 并逐项填真实值；cp state.json.example -> state.json；
#   2) 完成数据库备份并把 DB_BACKUP_CONFIRMED=1；
#   3) 确认新版本 migration 向后兼容并把 MIGRATION_COMPAT_CONFIRMED=1；
#   4) 确认切流窗口内冻结 schema 变更并把 SCHEMA_FREEZE_CONFIRMED=1；
#   5) 准备 idle 栈 compose（COMPOSE_FILE_IDLE）与镜像 TARGET_IMAGE_TAG；
#   6) 确认 CF 白名单/证书现状（本脚本不改 CF、不改证书、不改 listen 80）。
#
# 变量来源：全部见 env.sh.example 每项注释；端口/路径/upstream 无硬编码。
#
# 分阶段编排（切流窗口最小化：旁路验证全部通过后才切，切换只有 switch.sh 一步）：
#   P0 precheck        边界校验 + 并发闸 + 失败记忆 + gate 开关 + 必填项 + vhost 备份
#   P1 idle_started    启动 idle 栈（web/backend/daemon），等待其上线
#   P2 idle_verified   verify.sh all_idle：旁路 web(200)/backend(200|401)/daemon(online)
#   P3 daemon_online   drain.sh check_new：新 runtime online（旁路确认，流量仍在 active）
#   P4 switched        switch.sh to_idle：唯一改 vhost 的动作，失败自动回滚
#   P5 post_verified   verify.sh all_active：经反代验证 + vhost 静态校验
#   P6 drained         drain.sh drain_old --stop：活跃 run 归零后退役旧 daemon
#
# 成功判据：P0~P6 全通过，state.json phase=drained。
# 失败判据：任一阶段非 0 -> recover()：若已切流先 switch.sh rollback，再停 idle 栈，
#           记录失败记忆（同镜像 30 分钟退避）；P6 排空失败不回滚，仅告警保留旧 daemon。
#
# 回滚路径：switch.sh rollback（反向 sed 恢复 ACTIVE upstream + 备份兜底），
#   再由 drain.sh 保留旧 daemon 继续服务，确保「失败的那一侧永不接管流量」。
#
# 验证命令：
#   bash -n upgrade.sh verify.sh switch.sh drain.sh db_common.sh upgrade_cron.sh env.sh.example # L0 语法
#   bash upgrade.sh precheck                                  # 只跑前置门禁，不改动
#   bash upgrade.sh                                           # 全流程（由维护人在 /www 执行）
#   INHERIT_LOCK=1 bash upgrade.sh all                        # 由 upgrade_cron.sh 调用，复用其 flock
#   bash switch.sh status                                     # 事后确认 proxy_pass 目标
#   bash drain.sh status                                      # 事后确认 runtime 与活跃 run
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

log() { printf '[upgrade %s] %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG_FILE}" 2>/dev/null || printf '[upgrade] %s\n' "$*"; }
die() {
    log "ERROR: $*"
    if [ "${IN_RECOVER}" = "1" ]; then exit 1; fi
    recover "$*"
    exit 1
}

SWITCHED=0
IN_IDLE=0
IN_RECOVER=0

# ---------- 边界硬校验 ----------
assert_boundary() {
    local ok=0 d t
    for d in ${ALLOWED_SITE_DOMAINS}; do [ "${SITE_DOMAIN}" = "${d}" ] && ok=1; done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单 ${ALLOWED_SITE_DOMAINS}"
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${SITE_DOMAIN}${VHOST_FILE}" in *"${t}"*) die "命中禁用域名 token '${t}'（泊寓 multica-inner.inboyu.com），拒绝执行" ;; esac
    done
    [ "${WORKSPACE_ID}" = "3de29937-85bc-4e37-b2bf-901405f06931" ] || die "workspace 不是自建 work.kilvn.com"
    case "${VHOST_FILE}" in "${VHOST_DIR}"/*) ;; *) die "VHOST_FILE 路径非法" ;; esac
}

# ---------- 并发闸 ----------
acquire_lock() {
    if [ "${INHERIT_LOCK:-0}" = "1" ]; then
        log "复用上层 upgrade_cron.sh 已持有的并发锁 ${LOCK_FILE}"
        return 0
    fi
    command -v flock >/dev/null 2>&1 || die "缺少 flock，拒绝无并发保护地执行"
    exec 9>"${LOCK_FILE}" || die "无法打开锁文件 ${LOCK_FILE}"
    flock -n 9 || die "已有升级在持有锁 ${LOCK_FILE}，本次退出（不并发切换）"
    log "已获取并发锁 ${LOCK_FILE}"
}

# ---------- 失败记忆（同镜像 30 分钟退避，magpie 机制）----------
target_image_id() {
    local id
    [ -n "${TARGET_IMAGE_TAG}" ] || die "TARGET_IMAGE_TAG 未配置"
    id="$(docker inspect -f '{{.Id}}' "${TARGET_IMAGE_TAG}" 2>/dev/null || true)"
    [ -n "${id}" ] || die "无法取得镜像 ID（${TARGET_IMAGE_TAG}），无法做失败记忆"
    printf '%s' "${id}"
}

check_fail_memory() {
    local id="$1" ts now
    [ -f "${FAIL_FILE}" ] || return 0
    ts="$(grep -F "${id} " "${FAIL_FILE}" 2>/dev/null | tail -n1 | awk '{print $2}' || true)"
    [ -n "${ts}" ] || return 0
    now="$(date +%s)"
    if [ "$(( now - ts ))" -lt "${FAIL_BACKOFF_SECONDS}" ]; then
        die "镜像 ${id} 在 ${FAIL_BACKOFF_SECONDS}s 内失败过（记录于 ${ts}），退避中，拒绝重试"
    fi
    log "镜像 ${id} 已过退避期，允许继续"
}

record_fail() {
    local id="${1:-unknown}" ts
    ts="$(date +%s)"
    printf '%s %s\n' "${id}" "${ts}" >> "${FAIL_FILE}"
    log "已写入失败记忆：${id} @ ${ts}"
}

# ---------- 必填项与人为 gate ----------
check_gates() {
    local v
    for v in IDLE_WEB_PORT BACKEND_PROBE_PATH IDLE_BACKEND_HOST IDLE_BACKEND_PORT \
             TARGET_IMAGE_TAG OLD_DAEMON_CONTAINER NEW_DAEMON_CONTAINER \
             NGINX_CONTAINER ACTIVE_STACK IDLE_STACK WEB_CONTAINER BACKEND_CONTAINER \
             DAEMON_CONTAINER SQL_RUNTIME_STATUS SQL_ACTIVE_RUNS COMPOSE_FILE_IDLE; do
        [ -n "${!v}" ] || die "必填变量 ${v} 为空，请先在 env.sh 填真实值"
    done
    [ -n "${DATABASE_URL:-}" ] || [ -n "${BACKEND_CONTAINER:-}" ] || die "DATABASE_URL 与 BACKEND_CONTAINER 均为空，无法确定 DB 连接"
    [ "${MIGRATION_COMPAT_CONFIRMED}" = "1" ] || die "未确认 migration 向后兼容，禁止双写窗口"
    [ "${SCHEMA_FREEZE_CONFIRMED}" = "1" ] || die "未确认切流期间冻结 schema 变更，禁止切流"
    [ "${DB_BACKUP_CONFIRMED}" = "1" ] || die "未确认已完成数据库备份，禁止切流"
    [ -f "${COMPOSE_FILE_IDLE}" ] || die "idle 栈 compose 文件不存在：${COMPOSE_FILE_IDLE}"
    [ -f "${VHOST_FILE}" ] || die "vhost 文件不存在：${VHOST_FILE}"
    log "gate 全部通过：migration 兼容 / schema 冻结 / DB 备份已确认；DB 连接与 SQL 必填项已填"
}

# ---------- 现场容器名存在性校验（项目前缀 laradock，勿按 service 名猜）----------
assert_runtime_containers() {
    local c
    command -v docker >/dev/null 2>&1 || die "docker 命令不可用，无法校验现场容器名"
    for c in "${WEB_CONTAINER}" "${BACKEND_CONTAINER}" "${DAEMON_CONTAINER}" "${NGINX_CONTAINER}"; do
        docker inspect "${c}" >/dev/null 2>&1 || die "容器 ${c} 不存在（docker inspect 失败），请核对 env.sh 中的容器全名"
    done
    log "容器存在性校验通过：web=${WEB_CONTAINER} backend=${BACKEND_CONTAINER} daemon=${DAEMON_CONTAINER} nginx=${NGINX_CONTAINER}"
}

# ---------- 状态文件（仅替换 phase/last_error/updated_at，不重写其它内容）----------
write_state() {
    local phase="$1" err="${2:-}" tmp="${STATE_FILE}.tmp.$$"
    [ -f "${STATE_FILE}" ] || cp "${SCRIPT_DIR}/state.json.example" "${STATE_FILE}"
    sed -e "s|\"phase\": \"[^\"]*\"|\"phase\": \"${phase}\"|" \
        -e "s|\"last_error\": \"[^\"]*\"|\"last_error\": \"${err}\"|" \
        -e "s|\"updated_at\": \"[^\"]*\"|\"updated_at\": \"$(date -Iseconds)\"|" \
        "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || log "WARN: 状态文件写入失败"
}

# ---------- idle 栈启停 ----------
start_idle_stack() {
    log "启动 idle 栈 ${IDLE_STACK}（镜像 ${TARGET_IMAGE_TAG}）"
    docker compose -p "${IDLE_STACK}" -f "${COMPOSE_FILE_IDLE}" up -d || die "idle 栈启动失败"
    IN_IDLE=1
}

stop_idle_stack() {
    [ "${IN_IDLE}" -eq 1 ] || return 0
    log "停止 idle 栈 ${IDLE_STACK}（清理双写窗口）"
    docker compose -p "${IDLE_STACK}" -f "${COMPOSE_FILE_IDLE}" stop || log "停止 idle 栈失败，请人工确认"
    IN_IDLE=0
}

# ---------- 全局失败回滚 ----------
recover() {
    IN_RECOVER=1
    log "触发 recover：${1:-unknown}"
    if [ "${SWITCHED}" -eq 1 ]; then
        log "已切流，先回滚 vhost"
        bash "${SCRIPT_DIR}/switch.sh" rollback || log "switch rollback 失败，需人工恢复 ${VHOST_FILE}"
        SWITCHED=0
    fi
    stop_idle_stack
    record_fail "${IMAGE_ID:-unknown}"
    write_state "rolled_back" "${1:-unknown}" || log "WARN: 状态写入失败"
    log "升级失败且已回滚到生产版本：${1:-unknown}"
}

# ---------- 阶段实现 ----------
p0_precheck() {
    log "P0 precheck 开始"
    assert_boundary
    acquire_lock
    check_gates
    assert_runtime_containers
    local id; id="$(target_image_id)"; IMAGE_ID="${id}"
    check_fail_memory "${id}"
    mkdir -p "${BACKUP_DIR}"
    write_state "precheck"
    log "P0 完成，镜像 ID=${id}"
}

p1_idle_started() {
    log "P1 启动 idle 栈"
    start_idle_stack
    sleep "${PROBE_TIMEOUT}"
    write_state "idle_started"
}

p2_idle_verified() {
    log "P2 旁路验证 idle 侧（web/backend/daemon）"
    bash "${SCRIPT_DIR}/verify.sh" all_idle || die "旁路验证未通过，禁止切流"
    write_state "idle_verified"
}

p3_daemon_online() {
    log "P3 确认新 daemon runtime online（旁路，流量仍在 active）"
    bash "${SCRIPT_DIR}/drain.sh" check_new || die "新 daemon 未 online，禁止切流"
    write_state "new_daemon_online"
}

p4_switched() {
    log "P4 单点切换 vhost proxy_pass 到 idle（失败由 switch.sh 自动回滚）"
    bash "${SCRIPT_DIR}/switch.sh" to_idle || die "切换失败"
    SWITCHED=1
    write_state "switched"
}

p5_post_verified() {
    log "P5 切流后经反代验证"
    bash "${SCRIPT_DIR}/verify.sh" all_active || die "切流后验证失败"
    write_state "post_switch_verified"
}

p6_drained() {
    log "P6 旧 daemon 排空并退役（活跃 run 归零才 stop）"
    if bash "${SCRIPT_DIR}/drain.sh" drain_old --stop; then
        write_state "drained"
    else
        # 排空失败不回滚：新版本已切流且验证通过，保留旧 daemon 让人工决策更安全。
        log "WARN: 旧 daemon 排空/退役未完成，保留旧 daemon 继续服务，需人工跟进"
        write_state "drained_with_warning" "old daemon drain failed"
    fi
}

main() {
    local cmd="${1:-all}"
    assert_boundary
    mkdir -p "${WORK_DIR}" || { printf '[upgrade] 无法创建工作目录 %s\n' "${WORK_DIR}" >&2; exit 1; }
    if [ "${cmd}" = "precheck" ]; then
        p0_precheck
        log "precheck-only 完成，未启动容器、未切流"
        return 0
    fi
    [ "${cmd}" = "all" ] || die "未知子命令：${cmd}（precheck|all）"
    p0_precheck
    p1_idle_started
    p2_idle_verified
    p3_daemon_online
    p4_switched
    p5_post_verified
    p6_drained
    # 成功：清理该镜像的失败记忆，保留 idle 栈作为新的生产栈（旧栈由人工后续清理）。
    if [ -f "${FAIL_FILE}" ] && [ -n "${IMAGE_ID:-}" ]; then
        grep -Fv "${IMAGE_ID} " "${FAIL_FILE}" > "${FAIL_FILE}.tmp" || true
        mv -f "${FAIL_FILE}.tmp" "${FAIL_FILE}"
    fi
    log "升级完成：work.kilvn.com 已由验证过的新版本服务，旧栈待人工清理"
}

main "$@"
