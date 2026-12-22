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
#   P5.5 runtime_migrated  migrate_runtime.sh --apply：agent 绑定迁到新 online runtime
#   P6 drained         drain.sh drain_old --stop：旧 runtime 活跃 run 归零后退役旧 daemon，
#                      停旧栈 web/backend，翻转 .active-slot 完成自动对调
#
# 成功判据：P0~P6 全通过，state.json phase=drained；成功后 cleanup_rollback_backups
#           删除回滚备份（vhost 备份 / agent 迁移备份 / 旧栈容器），失败路径保留。
# 失败判据：任一阶段非 0 -> recover()：若已切流先 switch.sh rollback，再停 idle 栈，
#           记录失败记忆（同镜像 30 分钟退避）；P6 排空失败不回滚，保留旧栈，但仍翻转
#           .active-slot（vhost 已切，名义必须追上实际，否则下次 P4 校验失败停生产栈）。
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
source "${SCRIPT_DIR}/db_common.sh"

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
BACKOFF_HIT=0

# ---------- 边界硬校验 ----------
assert_boundary() {
    local ok=0 d t
    for d in ${ALLOWED_SITE_DOMAINS}; do [ "${SITE_DOMAIN}" = "${d}" ] && ok=1; done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单 ${ALLOWED_SITE_DOMAINS}"
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${SITE_DOMAIN}${VHOST_FILE}" in *"${t}"*) die "命中禁用域名 token '${t}'（泊寓 multica-inner.inboyu.com），拒绝执行" ;; esac
    done
    case "${WORKSPACE_ID}" in
    ''|*[!0-9a-fA-F-]*) die "WORKSPACE_ID 非法（空或格式错误），拒绝执行" ;;
esac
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
    local web backend
    [ -n "${TARGET_IMAGE_TAG:-}" ] || die "TARGET_IMAGE_TAG 未配置"
    [ -n "${BACKEND_IMAGE_TAG:-}" ] || die "BACKEND_IMAGE_TAG 未配置（双镜像指纹必需）"
    web="$(docker inspect -f '{{.Id}}' "${TARGET_IMAGE_TAG}" 2>/dev/null || true)"
    backend="$(docker inspect -f '{{.Id}}' "${BACKEND_IMAGE_TAG}" 2>/dev/null || true)"
    [ -n "${web}" ] || die "无法取得 web 镜像 ID（${TARGET_IMAGE_TAG}），无法做失败记忆"
    [ -n "${backend}" ] || die "无法取得 backend 镜像 ID（${BACKEND_IMAGE_TAG}），无法做失败记忆"
    printf '%s:%s' "${web}" "${backend}"
}

check_fail_memory() {
    local id="$1" ts now
    [ -f "${FAIL_FILE}" ] || return 0
    ts="$(grep -F "${id} " "${FAIL_FILE}" 2>/dev/null | tail -n1 | awk '{print $2}' || true)"
    [ -n "${ts}" ] || return 0
    now="$(date +%s)"
    if [ "$(( now - ts ))" -lt "${FAIL_BACKOFF_SECONDS}" ]; then
        BACKOFF_HIT=1
        die "镜像 ${id} 在 ${FAIL_BACKOFF_SECONDS}s 内失败过（记录于 ${ts}），退避中，拒绝重试"
    fi
    log "镜像 ${id} 已过退避期，允许继续"
}

record_fail() {
    local id="${1:-unknown}" ts
    if [ "${BACKOFF_HIT:-0}" -eq 1 ]; then
        log "退避命中，不重复写失败记忆：${id}"
        return 0
    fi
    ts="$(date +%s)"
    printf '%s %s\n' "${id}" "${ts}" >> "${FAIL_FILE}"
    log "已写入失败记忆：${id} @ ${ts}"
}

# ---------- 必填项与人为 gate ----------
check_gates() {
    local v
    for v in IDLE_WEB_PORT BACKEND_PROBE_PATH IDLE_BACKEND_HOST IDLE_BACKEND_PORT \
             TARGET_IMAGE_TAG BACKEND_IMAGE_TAG SLOT_FILE \
             OLD_DAEMON_CONTAINER NEW_DAEMON_CONTAINER \
             NGINX_CONTAINER ACTIVE_STACK IDLE_STACK WEB_CONTAINER BACKEND_CONTAINER \
             DAEMON_CONTAINER SQL_RUNTIME_STATUS SQL_ACTIVE_RUNS \
             SQL_RUNTIME_ID SQL_ACTIVE_RUNS_OLD COMPOSE_FILE_IDLE; do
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
    local c st
    command -v docker >/dev/null 2>&1 || die "docker 命令不可用，无法校验现场容器名"
    for c in "${WEB_CONTAINER}" "${BACKEND_CONTAINER}" "${DAEMON_CONTAINER}" "${NGINX_CONTAINER}"; do
        docker inspect "${c}" >/dev/null 2>&1 || die "容器 ${c} 不存在（docker inspect 失败），请核对 env.sh/slots.sh 容器全名"
        # 2026-12-14 修复：原校验只查存在，对 exited 容器也返回成功；改校验 running，
        # 避免承载栈已停时仍继续升级（P4 会把流量切到半死栈）。
        st="$(docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
        [ "${st}" = "true" ] || die "容器 ${c} 未在运行（State.Running=${st}），拒绝继续升级"
    done
    log "容器运行态校验通过（均 running）：web=${WEB_CONTAINER} backend=${BACKEND_CONTAINER} daemon=${DAEMON_CONTAINER} nginx=${NGINX_CONTAINER}"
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
    log "启动 idle 栈 ${IDLE_STACK} 的 multica 三件套（镜像 ${TARGET_IMAGE_TAG}）"
    # 2026-12-14 修复：IDLE 栈可能是完整 compose（141 service，对调后 IDLE=主栈），
    # 必须显式只起 web/backend/daemon 三件套 + --no-deps，否则 up -d 会连带拉起整栈。
    # DB 由 ACTIVE 栈承载已就绪；卷已初始化（peer 的 multica-init 首跑已完成）。
    # 2026-12-14 二次审计 M-1/H-1：daemon 必须 force-recreate，保证每次升级都是新容器新 hostname，
    # 注册成全新 runtime；否则 stop 未 rm 的旧容器被复用 → hostname/runtime 不变或命中历史 offline 记录。
    # web/backend 不需要新 hostname，普通 up 即可（避免无谓重建）。
    docker compose -p "${IDLE_STACK}" -f "${COMPOSE_FILE_IDLE}" up -d --no-deps \
        "${WEB_SERVICE}" "${BACKEND_SERVICE}" || die "idle 栈 web/backend 启动失败"
    docker compose -p "${IDLE_STACK}" -f "${COMPOSE_FILE_IDLE}" up -d --no-deps --force-recreate \
        "${DAEMON_SERVICE}" || die "idle 栈 daemon 强制重建失败"
    IN_IDLE=1
}

stop_idle_stack() {
    [ "${IN_IDLE}" -eq 1 ] || return 0
    log "停止 idle 栈 ${IDLE_STACK} 的 multica 三件套（清理双写窗口）"
    docker compose -p "${IDLE_STACK}" -f "${COMPOSE_FILE_IDLE}" stop \
        "${WEB_SERVICE}" "${BACKEND_SERVICE}" "${DAEMON_SERVICE}" || log "停止 idle 栈失败，请人工确认"
    IN_IDLE=0
}

# ---------- 全局失败回滚 ----------
# 翻转 ACTIVE/IDLE 标志（升级成功后自动对调，让名义追上已切流的实际承载栈）。
# 标志文件由 slots.sh 读取；翻转后下一轮升级的 ACTIVE=本轮新承载栈、IDLE=本轮旧栈。
flip_active_slot() {
    local cur new tmp soft="${1:-}"
    [ -n "${SLOT_FILE:-}" ] || { [ "${soft}" = "soft" ] && return 1 || die "SLOT_FILE 未配置，拒绝翻转"; }
    cur="$(tr -d '[:space:]' < "${SLOT_FILE}" 2>/dev/null || true)"
    case "${cur}" in
        primary)   new="secondary" ;;
        secondary) new="primary" ;;
        *) [ "${soft}" = "soft" ] && return 1 || die ".active-slot 值非法（'${cur}'），拒绝翻转" ;;
    esac
    tmp="${SLOT_FILE}.tmp.$$"
    if ! printf '%s\n' "${new}" > "${tmp}" || ! mv -f "${tmp}" "${SLOT_FILE}"; then
        rm -f "${tmp}"
        [ "${soft}" = "soft" ] && return 1 || die "翻转 .active-slot 失败"
    fi
    log ".active-slot 已翻转：${cur} -> ${new}（下一轮 idle=本轮旧栈）"
}

# 停旧栈 web/backend（2026-12-14 用户授权：切流成功后彻底清理旧栈）。
# P6 阶段只 stop 不 rm：成功前容器保留，switch.sh rollback 仍可临时重启回滚；
# 升级成功后由 cleanup_rollback_backups 删除旧栈容器。
stop_old_web_backend() {
    local ow="${WEB_CONTAINER}" ob="${BACKEND_CONTAINER}"
    log "停旧栈 web=${ow} backend=${ob}（成功前保留容器便于回滚）"
    docker stop "${ow}" "${ob}" || log "WARN: 停旧 web/backend 有失败，请人工确认容器状态"
}

# ---------- 成功后清理回滚备份 ----------
# 回滚备份只用于「升级失败回滚」：vhost 备份（switch.sh to_idle 前创建）、
# agent 迁移备份（migrate_runtime.sh --apply 写入）、旧栈容器（P6 停掉、stop 不 rm）。
# 升级成功（P0~P6 全通过）后这些都不再需要，统一删除释放磁盘；
# 失败路径（recover）保留备份，供回滚/人工核查使用。
cleanup_rollback_backups() {
    local f c
    if [ -d "${BACKUP_DIR}" ]; then
        for f in "${BACKUP_DIR}/$(basename "${VHOST_FILE}")."*; do
            [ -e "${f}" ] || continue
            rm -f "${f}" && log "已清理 vhost 回滚备份：${f}"
        done
    fi
    if [ -f "${SCRIPT_DIR}/.migrate-agent-backup" ]; then
        rm -f "${SCRIPT_DIR}/.migrate-agent-backup" && log "已清理 agent 迁移回滚备份：.migrate-agent-backup"
    fi
    for c in "${WEB_CONTAINER}" "${BACKEND_CONTAINER}" "${DAEMON_CONTAINER}"; do
        docker inspect "${c}" >/dev/null 2>&1 || continue
        if docker rm "${c}" >/dev/null 2>&1; then
            log "已删除旧栈回滚容器：${c}"
        else
            log "WARN: 旧栈容器 ${c} 删除失败（可能仍在运行），保留待人工确认"
        fi
    done
}

recover() {
    IN_RECOVER=1
    log "触发 recover：${1:-unknown}"
    local rb_ok=0
    if [ "${SWITCHED}" -eq 1 ]; then
        log "已切流，先回滚 vhost"
        bash "${SCRIPT_DIR}/switch.sh" rollback || rb_ok=1
        # 2026-12-14 四轮审计 L-3：rollback 失败时 vhost 仍指向新栈，此时绝不能停 idle 栈，
        # 否则 vhost→已停新栈、旧栈也未接管 → 全站 502。硬失败交人工核对。
        [ "${rb_ok}" -eq 0 ] || die "vhost rollback 失败，拒绝停 idle 栈；请人工核对 ${VHOST_FILE}"
        SWITCHED=0
        # 2026-12-14 修复 P1-2：若 P5.5 已把 agent 绑到新 runtime，回滚时须迁回旧 runtime，
        # 否则 vhost 回到旧栈、新栈被停后这些 agent 卡 queued。
        # 此时标志尚未翻转（flip 在 P6 末），独立进程读到 OLD=旧栈/NEW=新栈，角色正确。
        bash "${SCRIPT_DIR}/migrate_runtime.sh" --rollback || log "agent runtime 回滚失败，需人工核对绑定"
    fi
    stop_idle_stack
    # 2026-12-14 修复 P3-1：P0 早期失败时 IMAGE_ID 未赋值，不写 unknown 垃圾记忆。
    if [ -n "${IMAGE_ID:-}" ]; then record_fail "${IMAGE_ID}"; else log "无镜像 ID，不写失败记忆"; fi
    write_state "rolled_back" "${1:-unknown}" || log "WARN: 状态写入失败"
    log "升级失败且已回滚到生产版本：${1:-unknown}"
}

# ---------- 标志/vhost 一致性自愈（P0-2 兜底）----------
# 若上次切流成功但 .active-slot 翻转失败（或人工异常切流），vhost 会指向 IDLE。
# 此时若不翻正，下一轮 P4 会校验「vhost 全指向 ACTIVE」失败 → recover 停承载栈 → 502。
self_heal_slot() {
    local cnt_a cnt_i saved_lock
    saved_lock="${LOCK_FILE:-}"
    cnt_a="$(grep -Fc "proxy_pass ${ACTIVE_WEB_UPSTREAM};" "${VHOST_FILE}" 2>/dev/null || true)"
    cnt_i="$(grep -Fc "proxy_pass ${IDLE_WEB_UPSTREAM};" "${VHOST_FILE}" 2>/dev/null || true)"
    [ "${cnt_i}" -gt 0 ] && [ "${cnt_a}" -eq 0 ] || return 0
    if [ "${AUTO_HEAL:-1}" -ne 1 ]; then
        log "WARN: 标志与 vhost 不一致，但 precheck 只读模式不自动翻正，请人工核对"
        return 0
    fi
    log "WARN: vhost 指向 IDLE(${IDLE_WEB_UPSTREAM}) 非 ACTIVE(${ACTIVE_WEB_UPSTREAM})，疑似上次标志翻转失败，自愈翻正"
    # soft：翻正失败绝不能 die→recover（recover 会 stop IDLE，而异常态下 IDLE 正是承载栈）。
    # 直接 return 1 让 set -e 中止 precheck，不碰 vhost/容器/标志，交人工处理。
    flip_active_slot soft || { log "标志翻正失败，中止升级，请人工核对 .active-slot 与 vhost"; return 1; }
    # 重新 source 让本 shell 及后续子进程的角色变量同步刷新（slots.sh 读新标志重算）
    source "${SCRIPT_DIR}/env.sh"
    LOCK_FILE="${saved_lock}"
    log "自愈完成：ACTIVE=${ACTIVE_WEB_UPSTREAM} IDLE=${IDLE_WEB_UPSTREAM}"
}

# 审计 M-3：若 IDLE daemon 仍在运行且有活跃 run，P1 的 force-recreate 会中断任务。
# 此时 vhost 仍在 ACTIVE 栈、不会下线；拒绝升级交人工排空，不冒险杀掉承载任务的 daemon。
assert_idle_daemon_drained() {
    local cid="${IDLE_DAEMON_CONTAINER:-}" running host name rid cnt
    [ -n "${cid}" ] || return 0
    command -v docker >/dev/null 2>&1 || return 0
    running="$(docker inspect -f '{{.State.Running}}' "${cid}" 2>/dev/null || true)"
    [ "${running}" = "true" ] || return 0
    host="$(docker exec "${cid}" hostname 2>/dev/null || true)"
    case "${host}" in
        ''|*[!a-zA-Z0-9]*) log "WARN: IDLE daemon hostname 获取失败，跳过存量 run 检查"; return 0 ;;
    esac
    name="${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${host}}"
    rid="$(db_query "SELECT id FROM agent_runtime WHERE name = '${name}' AND workspace_id = '${WORKSPACE_ID}' ORDER BY created_at DESC LIMIT 1" 2>/dev/null || true)"
    case "${rid}" in
        ''|*[!0-9a-fA-F-]*) log "WARN: IDLE daemon runtime 查询失败，跳过存量 run 检查"; return 0 ;;
    esac
    cnt="$(db_query "SELECT COUNT(*) FROM agent_task_queue WHERE runtime_id = '${rid}' AND status IN ('queued','dispatched','running')" 2>/dev/null || true)"
    case "${cnt}" in
        ''|*[!0-9]*) log "WARN: IDLE daemon 活跃 run 查询失败，跳过存量 run 检查"; return 0 ;;
    esac
    [ "${cnt}" = "0" ] || die "IDLE daemon (${cid}) 上还有 ${cnt} 个活跃 run，拒绝升级（force-recreate 会中断任务），请人工排空"
}

# ---------- 阶段实现 ----------
p0_precheck() {
    log "P0 precheck 开始"
    assert_boundary
    acquire_lock
    self_heal_slot
    check_gates
    assert_idle_daemon_drained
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

p55_runtime_migrated() {
    log "P5.5 迁移 agent runtime 绑定到新 online runtime（切流后旧 runtime 将退役）"
    bash "${SCRIPT_DIR}/migrate_runtime.sh" --apply || die "runtime 绑定迁移失败（agent 会卡 queued），升级中止"
    write_state "runtime_migrated"
}

p6_drained() {
    log "P6 旧 daemon 排空并退役（旧 runtime 活跃 run 归零才 stop）"
    local flip_ok=1
    if bash "${SCRIPT_DIR}/drain.sh" drain_old --stop; then
        stop_old_web_backend
    else
        log "WARN: 旧 daemon 排空/退役未完成，保留旧栈继续服务，需人工跟进；不写镜像指纹以便次日重试"
        write_state "drained_with_warning" "old daemon drain failed"
        # vhost 已切，即使 drain 失败也必须翻正标志（否则下次 P4 校验失败），但整体返回 1
        flip_active_slot soft || flip_ok=0
        return 1
    fi
    # vhost 已切到新栈，名义必须追上实际。
    # 2026-12-14 修复 P0-2：flip 用 soft 模式——失败只告警不 die，
    # 避免 recover 把 vhost 回滚到已被 P6 停光的旧栈、而新栈也被 stop → 全站 502。
    # 失败返回非 0 → cron 不写指纹 → 下次 P0 的 self_heal_slot 会翻正标志并重载角色。
    flip_active_slot soft || flip_ok=0
    if [ "${flip_ok}" -eq 1 ]; then
        write_state "drained"
        return 0
    fi
    write_state "drained_with_warning" "flag flip failed"
    return 1
}

main() {
    local cmd="${1:-all}"
    assert_boundary
    mkdir -p "${WORK_DIR}" || { printf '[upgrade] 无法创建工作目录 %s\n' "${WORK_DIR}" >&2; exit 1; }
    if [ "${cmd}" = "precheck" ]; then
        AUTO_HEAL=0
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
    p55_runtime_migrated
    p6_drained || return 1
    # 成功：清理该镜像的失败记忆，保留新栈作为生产栈；
    # 旧栈容器/回滚备份仅用于失败回滚，升级成功后删除释放磁盘。
    if [ -f "${FAIL_FILE}" ] && [ -n "${IMAGE_ID:-}" ]; then
        grep -Fv "${IMAGE_ID} " "${FAIL_FILE}" > "${FAIL_FILE}.tmp" || true
        mv -f "${FAIL_FILE}.tmp" "${FAIL_FILE}"
    fi
    cleanup_rollback_backups
    log "升级完成：work.kilvn.com 已由验证过的新版本服务，旧栈已停并清理、.active-slot 已对调"
}

main "$@"
