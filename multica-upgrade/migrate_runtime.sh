#!/usr/bin/env bash
# =============================================================================
# migrate_runtime.sh —— 把 agent 的 runtime 绑定从退役（offline）runtime 迁到新 online runtime
#
# 背景（2026-12-14 升级遗留）：upgrade.sh 重建 daemon 后，容器 hostname 变 →
#   新 runtime 注册 → 但 agent.runtime_id 仍指向旧 runtime → 所有 run 卡 queued
#   无人接单（MY-7 现象）。upgrade.sh 不做这步，必须显式迁移。
#
# 机制：SQL UPDATE，幂等。目标 runtime = 新 daemon hostname 对应的 online runtime；
#   迁移对象 = 本 workspace 内所有绑在 offline runtime 上的 agent。
#   迁的是 agent 级绑定，不碰 agent_task_queue 里存量 run 的 runtime_id
#   （存量 run 继续由旧 daemon 跑完，drain 按归属过滤等它们排空）。
#
# 用法：
#   bash migrate_runtime.sh --dry-run   # 只读：打印新 runtime id 与待迁移清单（不写库）
#   bash migrate_runtime.sh --apply     # 执行 UPDATE 并复核迁移后为 0（写库，仅升级切流后调用）
#
# 边界：仅 work.kilvn.com 自建 workspace（env.sh WORKSPACE_ID 硬校验）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/db_common.sh"
# 本轮迁移名单备份：--apply 写入（old runtime id + 被迁移 agent id 列表），
# recover 时仅按名单精确迁回，避免把新 runtime 上本就存在的 agent 一并误迁（审计 M-2）。
MIGRATE_BACKUP="${SCRIPT_DIR}/.migrate-agent-backup"

log() { printf '[migrate %s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '[migrate ERROR] %s\n' "$*" >&2; exit 1; }

assert_boundary() {
    local ok=0 d
    for d in ${ALLOWED_SITE_DOMAINS}; do [ "${SITE_DOMAIN}" = "${d}" ] && ok=1; done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单 ${ALLOWED_SITE_DOMAINS}，拒绝执行"
    case "${WORKSPACE_ID}" in
        ''|*[!0-9a-fA-F-]*) die "WORKSPACE_ID 非法（空或格式错误），拒绝执行" ;;
    esac
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${SITE_DOMAIN}" in *"${t}"*) die "命中禁用域名 token，拒绝执行" ;; esac
    done
}

# 新 daemon 的 online runtime id（hostname 从 NEW_DAEMON_CONTAINER 动态取）
new_runtime_id() {
    local host name id
    assert_db_sql SQL_RUNTIME_ID SQL_RUNTIME_STATUS
    host="$(resolve_daemon_hostname)"
    name="${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${host}}"
    id="$(db_query "${SQL_RUNTIME_ID//%s/${name}}" 2>/dev/null || true)"
    case "${id}" in
        ''|*[!0-9a-fA-F-]*) printf '%s' '-1' ;;
        *) printf '%s' "${id}" ;;
    esac
}

# 旧 daemon（本轮 ACTIVE，P6 将退役）的 runtime id。
# 2026-12-14 修复：原用 status <> online 筛选待迁移 agent，但 P5.5 执行时
# 旧 daemon 尚未 stop（P6 才停），两个 runtime 都 online → 匹配 0 个 agent →
# 迁移空转 → P6 停旧 daemon 后 agent 绑在 offline runtime，run 全卡 queued。
# 改为按 OLD_DAEMON_CONTAINER 的 hostname 精确定位 runtime，不依赖 status；
# 查询也不带 status='online'，旧 runtime 万一已 offline 仍能定位。
old_runtime_id() {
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

# 待迁移 agent 的 WHERE 条件：本 workspace 内绑在「旧 daemon runtime」上的。
# 精确按 runtime id，不看 status（P5.5 新旧 runtime 都 online）。
old_runtime_where() {
    printf "workspace_id = '%s' AND runtime_id = '%s'" "${WORKSPACE_ID}" "$1"
}

# recover 专用：把本轮迁移过的 agent 从新 runtime 精确迁回旧 runtime（仅切流已回滚时调用）。
# 审计 M-2：按 --apply 时记录的 agent id 名单迁回，不按 runtime_id 全量迁，
# 且校验备份中的 oldid 与当前 ACTIVE daemon 的 runtime 一致（排除上一轮残留备份）。
rollback() {
    local saved_old agent_ids cur_old in_list cnt
    if [ ! -f "${MIGRATE_BACKUP}" ]; then
        log "无迁移名单备份（P5.5 未执行或已回滚），无需回滚"
        return 0
    fi
    saved_old="$(sed -n '1p' "${MIGRATE_BACKUP}" 2>/dev/null | tr -d '[:space:]')"
    agent_ids="$(sed -n '2p' "${MIGRATE_BACKUP}" 2>/dev/null | tr -d '[:space:]')"
    case "${saved_old}" in
        ''|*[!0-9a-fA-F-]*) log "迁移名单备份格式错误（oldid='${saved_old}'），跳过回滚"; return 1 ;;
    esac
    cur_old="$(old_runtime_id)"
    [ "${cur_old}" != "-1" ] || { log "当前 ACTIVE runtime 查询失败，跳过回滚"; return 1; }
    if [ "${saved_old}" != "${cur_old}" ]; then
        log "迁移名单备份属上一轮（${saved_old} != 当前 ${cur_old}），跳过回滚"
        return 0
    fi
    if [ -z "${agent_ids}" ]; then
        log "迁移名单为空，无需回滚"
        return 0
    fi
    in_list="$(printf '%s' "${agent_ids}" | sed "s/,/', '/g; s/^/'/; s/$/'/")"
    cnt="$(db_query "SELECT COUNT(*) FROM agent WHERE workspace_id = '${WORKSPACE_ID}' AND id IN (${in_list}) AND runtime_id = '${saved_old}'" 2>/dev/null || true)"
    case "${cnt}" in
        ''|*[!0-9]*) log "回滚名单校验查询失败（'${cnt}'），跳过"; return 1 ;;
    esac
    if [ "${cnt}" -gt 0 ]; then
        log "名单中 ${cnt} 个 agent 尚未迁回（可能回滚未执行完），无需重复操作"
        return 0
    fi
    db_query "UPDATE agent SET runtime_id = '${saved_old}' WHERE workspace_id = '${WORKSPACE_ID}' AND id IN (${in_list})" >/dev/null 2>&1 || {
        log "精确回滚 UPDATE 失败，需人工核对 agent runtime_id"
        return 1
    }
    log "已将名单中的 agent 精确迁回 runtime ${saved_old}"
    return 0
}

main() {
    local mode="${1:-}"
    assert_boundary
    case "${mode}" in
        --dry-run|--apply) ;;
        --rollback) rollback; return $? ;;
        *) die "用法：migrate_runtime.sh --dry-run|--apply|--rollback" ;;
    esac

    local newid oldid cnt where
    newid="$(new_runtime_id)"
    [ "${newid}" != "-1" ] || die "新 daemon runtime 未 online 或查询失败（hostname=$(resolve_daemon_hostname)），拒绝迁移"
    oldid="$(old_runtime_id)"
    [ "${oldid}" != "-1" ] || die "旧 daemon runtime 查询失败（容器=${OLD_DAEMON_CONTAINER}），拒绝迁移"
    # 稳态下 NEW daemon 未启动，dry-run 取到的 newid 可能等于 oldid，放行以便验证 SQL 链路；
    # 真实切流后的 --apply 必须是两个不同 runtime，否则等于没重建 daemon，拒绝迁移防空转。
    if [ "${mode}" = "--apply" ] && [ "${oldid}" = "${newid}" ]; then
        die "新旧 runtime 相同（${oldid}），daemon 未重建、无新 runtime，拒绝迁移"
    fi
    where="$(old_runtime_where "${oldid}")"
    cnt="$(db_query "SELECT COUNT(*) FROM agent WHERE ${where}" 2>/dev/null || true)"
    case "${cnt}" in
        ''|*[!0-9]*) die "待迁移 agent 数查询失败（返回 '${cnt}'），拒绝继续" ;;
    esac

    log "目标 runtime id=${newid}；待迁移 agent 数=${cnt}（模式=${mode}）"
    if [ "${mode}" = "--dry-run" ]; then
        if [ "${cnt}" -gt 0 ]; then
            db_query "SELECT name || ' | ' || runtime_id FROM agent WHERE ${where} ORDER BY name"
        else
            log "无 agent 绑在旧 daemon runtime（已迁移或本就健康）"
        fi
        log "dry-run 完成，未写库"
        return 0
    fi

    if [ "${cnt}" -gt 0 ]; then
        local agent_ids
        # 审计 M-2：UPDATE 前先落盘被迁移的 agent id 名单，recover 时按名单精确迁回。
        # 先写名单再 UPDATE：即使 UPDATE 中途失败，rollback 也能读到名单且检测到 agent 仍在旧 runtime，安全跳过。
        agent_ids="$(db_query "SELECT string_agg(id::text, ',') FROM agent WHERE ${where}" 2>/dev/null || true)"
        case "${agent_ids}" in
            ''|*[!0-9a-fA-F,-]*|,*|*,|*,,*) die "迁移名单查询失败（'${agent_ids}'），拒绝继续" ;;
        esac
        printf '%s\n%s\n' "${oldid}" "${agent_ids}" > "${MIGRATE_BACKUP}.tmp.$$" \
            && mv -f "${MIGRATE_BACKUP}.tmp.$$" "${MIGRATE_BACKUP}" \
            || die "写迁移名单备份失败，回滚将无法精确执行"
        db_query "UPDATE agent SET runtime_id = '${newid}' WHERE ${where}" >/dev/null 2>&1 \
            || die "UPDATE agent SET runtime_id 失败，请人工核查"
        local after
        after="$(db_query "SELECT COUNT(*) FROM agent WHERE ${where}" 2>/dev/null || true)"
        [ "${after}" = "0" ] || die "迁移后仍有 ${after} 个 agent 绑在旧 runtime，请人工核查"
        log "已迁移 ${cnt} 个 agent 到 runtime ${newid}，复核旧 runtime 绑定数=0"
    else
        log "无需迁移（待迁移数=0）"
    fi
}

main "$@"
