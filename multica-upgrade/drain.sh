#!/usr/bin/env bash
# =============================================================================
# drain.sh —— daemon 排空与退役（基于 runtime online + 活跃 run 数）
#
# 机制依据（维护人现场核实，勿套用 opencode 裸 daemon 语义）：
#   Multica daemon 用 PAT（tokens 表中 arm-daemon）连 backend；runtime 表记录
#   "Opencode (<hostname>)" 且 status=online。当前版本未证明支持跨容器 handoff，
#   因此流程为：新 daemon 在旁路启动 -> 确认新 runtime online -> 切流 ->
#   旧 daemon 活跃 run 排空 -> 退役旧 daemon。不依赖 owner 连接/handoff ticket。
#
# 前置条件：
#   1) idle 栈 daemon 已由维护人启动；DAEMON_HOSTNAME 可留空，脚本会从
#      NEW_DAEMON_CONTAINER 容器动态取 hostname（新容器 ID 前 12 位）；
#   2) verify.sh daemon 已确认新 runtime online；
#   3) DB 只读凭据与 SQL 模板由维护人核实（表名/状态值不能猜）。
#
# 变量来源：DAEMON_HOSTNAME、SQL_RUNTIME_STATUS、SQL_ACTIVE_RUNS、DRAIN_TIMEOUT、
#   DRAIN_POLL、OLD_DAEMON_CONTAINER 见 env.sh 注释。
#
# 成功判据：
#   check_new : 新 runtime status == online；
#   drain_old : 活跃 run 数连续采样降到 0，且在 DRAIN_TIMEOUT 内完成；
#   退役      : 仅在活跃 run=0 后执行 docker stop OLD_DAEMON_CONTAINER。
# 失败判据：SQL 查询失败/超时/活跃 run 未清零 -> 保留旧 daemon 不退役，返回非 0。
#
# 回滚路径：本脚本不切流，回滚由 switch.sh rollback 负责；drain 失败不得触发
#   强制杀旧 daemon，也不得回滚已验证的新版本（保守：保留旧 daemon 待人工决策）。
#
# 验证命令：
#   bash drain.sh status              # 打印新 runtime 状态与活跃 run 数
#   bash drain.sh check_new           # 门禁：新 daemon runtime online
#   bash drain.sh drain_old           # 轮询排空，不停止容器
#   bash drain.sh drain_old --stop    # 排空后停止旧 daemon 容器
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/db_common.sh"

log() { printf '[drain %s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '[drain ERROR] %s\n' "$*" >&2; exit 1; }

assert_boundary() {
    local ok=0 d t
    for d in ${ALLOWED_SITE_DOMAINS}; do [ "${SITE_DOMAIN}" = "${d}" ] && ok=1; done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单，拒绝执行"
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${SITE_DOMAIN}" in *"${t}"*) die "命中禁用域名 token，拒绝执行" ;; esac
    done
    case "${WORKSPACE_ID}" in
    ''|*[!0-9a-fA-F-]*) die "WORKSPACE_ID 非法（空或格式错误），拒绝执行" ;;
esac
}

runtime_name() {
    local h
    h="$(resolve_daemon_hostname)"
    printf '%s' "${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${h}}"
}

runtime_status_of() {
    local name="$1" sql
    assert_db_sql SQL_RUNTIME_STATUS
    sql="${SQL_RUNTIME_STATUS//%s/${name}}"
    db_query "${sql}" 2>/dev/null || printf 'QUERY_FAILED'
}

get_runtime_status() {
    runtime_status_of "$(runtime_name)"
}

# 当前承载栈（ACTIVE）daemon 的 runtime 名：稳态诊断用。
# 稳态下 ACTIVE daemon 恒 running，而 NEW/IDLE daemon 可能已停（取不到 hostname），
# 故 status 子命令默认看 ACTIVE，避免升级窗口外无法诊断。
active_runtime_name() {
    local h
    [ -n "${DAEMON_CONTAINER:-}" ] || return 1
    command -v docker >/dev/null 2>&1 || return 1
    h="$(docker exec "${DAEMON_CONTAINER}" hostname 2>/dev/null || true)"
    case "${h}" in
        ''|*[!a-zA-Z0-9]*) return 1 ;;
    esac
    printf '%s' "${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${h}}"
}

# 活跃 run 查询与 DB 连接统一走 db_common.sh。
# 2026-12-14 修复：drain_old 改用「归属过滤」——只数不属于新 runtime 的活跃 run
# （= 旧 daemon 上未跑完的存量），避免全局活跃 run 因新任务持续提交而永远排不空、
# 700s 超时 drained_with_warning。升级 cron 的 wait_idle 仍用全局 SQL_ACTIVE_RUNS
# （升级前等全局空闲，保守），两者分工不同。

# 新 runtime id（新 daemon hostname 对应的 online runtime），查询失败返回 -1
get_new_runtime_id() {
    local sql id
    assert_db_sql SQL_RUNTIME_ID
    sql="${SQL_RUNTIME_ID//%s/$(runtime_name)}"
    id="$(db_query "${sql}" 2>/dev/null || true)"
    case "${id}" in
        ''|*[!0-9a-fA-F-]*) printf '%s' '-1' ;;
        *) printf '%s' "${id}" ;;
    esac
}

# 旧 daemon 名下的活跃 run 数（精确只数 runtime_id = 旧 runtime 的存量）；
# 2026-12-14 二次修复：原按「不属于新 runtime」统计会把第三方的 run 也算进来，
# 且 runtime_id IS NULL 的孤儿 run 永远排不空。改为精确匹配旧 runtime id。
# 查询失败返回 -1。
get_old_runtime_id() {
    local host name id
    [ -n "${OLD_DAEMON_CONTAINER:-}" ] || { printf '%s' '-1'; return; }
    command -v docker >/dev/null 2>&1 || { printf '%s' '-1'; return; }
    host="$(docker exec "${OLD_DAEMON_CONTAINER}" hostname 2>/dev/null || true)"
    case "${host}" in
        ''|*[!a-zA-Z0-9]*) printf '%s' '-1'; return ;;
    esac
    name="${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${host}}"
    id="$(db_query "SELECT id FROM agent_runtime WHERE name = '${name}' AND workspace_id = '${WORKSPACE_ID}' ORDER BY created_at DESC LIMIT 1" 2>/dev/null || true)"
    case "${id}" in
        ''|*[!0-9a-fA-F-]*) printf '%s' '-1' ;;
        *) printf '%s' "${id}" ;;
    esac
}

get_old_active_runs() {
    local oldid n
    assert_db_sql SQL_ACTIVE_RUNS_OLD
    oldid="$(get_old_runtime_id)"
    [ "${oldid}" != "-1" ] || { printf '%s' '-1'; return; }
    n="$(db_query "${SQL_ACTIVE_RUNS_OLD//%s/${oldid}}" 2>/dev/null || true)"
    case "${n}" in
        ''|*[!0-9]*) printf '%s' '-1' ;;
        *) printf '%s' "${n}" ;;
    esac
}

check_new() {
    local status
    status="$(get_runtime_status)"
    log "新 daemon runtime='$(runtime_name)' status='${status}'"
    [ "${status}" = "${DAEMON_RUNTIME_ONLINE}" ] || die "新 daemon runtime 未 online（实际 '${status}'），不得切流"
}

drain_old() {
    local stop_flag="${1:-}" deadline=$(( $(date +%s) + DRAIN_TIMEOUT )) runs
    while :; do
        runs="$(get_old_active_runs)"
        if [ "${runs}" = "-1" ]; then
            die "活跃 run SQL 查询失败，保守不退役旧 daemon（请核实 SQL_ACTIVE_RUNS）"
        fi
        log "活跃 run 数=${runs}"
        [ "${runs}" -eq 0 ] && break
        [ "$(date +%s)" -ge "${deadline}" ] && die "排空超时（${DRAIN_TIMEOUT}s），仍余 ${runs} 个活跃 run；保留旧 daemon，需人工决策"
        sleep "${DRAIN_POLL}"
    done
    log "旧 daemon 活跃 run 已清零"
    if [ "${stop_flag}" = "--stop" ]; then
        [ -n "${OLD_DAEMON_CONTAINER}" ] || die "OLD_DAEMON_CONTAINER 未配置，拒绝执行 docker stop"
        log "停止旧 daemon 容器 ${OLD_DAEMON_CONTAINER}"
        docker stop "${OLD_DAEMON_CONTAINER}"
    else
        log "未指定 --stop，仅完成排空判定，未停止旧 daemon"
    fi
}

main() {
    local cmd="${1:-status}"
    assert_boundary
    assert_db_sql SQL_RUNTIME_STATUS SQL_ACTIVE_RUNS SQL_RUNTIME_ID SQL_ACTIVE_RUNS_OLD
    case "${cmd}" in
        status)
            local aname
            if aname="$(active_runtime_name)"; then
                log "ACTIVE runtime='${aname}' status='$(runtime_status_of "${aname}")' 全局活跃run=$(get_active_runs)"
            else
                log "ACTIVE daemon 容器 ${DAEMON_CONTAINER:-未配置} 不可用，回退 NEW runtime='$(runtime_name)' status='$(get_runtime_status)' 全局活跃run=$(get_active_runs)"
            fi
            ;;
        check_new) check_new ;;
        drain_old)
            check_new
            drain_old "${2:-}"
            ;;
        *) die "未知子命令：${cmd}（status|check_new|drain_old [--stop]）" ;;
    esac
}

main "$@"
