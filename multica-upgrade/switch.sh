#!/usr/bin/env bash
# =============================================================================
# switch.sh —— 只改 vhost 的 proxy_pass 目标，原子切换 + 自动回滚
#
# 前置条件：
#   1) verify.sh all_idle 已通过（idle 侧 web/backend/daemon 均健康）；
#   2) 维护人已确认可由本脚本执行 nginx -t / reload；
#   3) 仅 work.kilvn.com；VHOST_FILE 命中 inboyu/multica-inner 立即拒绝。
#
# 变量来源：ACTIVE_WEB_UPSTREAM / IDLE_WEB_UPSTREAM 从 VHOST_FILE 现场抄录与 idle
#   栈容器命名得出；BACKUP_DIR、NGINX_CONTAINER、NGINX_TEST_CMD、NGINX_RELOAD_CMD 见 env.sh 注释。
#   docker exec 的容器名必须来自 NGINX_CONTAINER，切换/回滚前用 docker inspect 校验，
#   名字错立即报错退出，不进入 sed 改写，避免静默回滚掩盖问题。
#
# 成功判据：
#   - vhost 内全部 proxy_pass 均指向目标 upstream（/api/ 与 / 两处都改）；
#   - listen 80、CF IP allow/deny、/api/ 的 no-store 原样保留；
#   - nginx -t 通过且 reload 成功。
# 失败判据：上述任一不满足，立即回滚到切换前目标（再从备份兜底）。
#
# 回滚路径：
#   to_idle 失败 -> rollback（IDLE->ACTIVE）-> 仍失败则用 BACKUP_DIR 里的原文 cp 恢复。
#   回滚是同一份 vhost 的反向 sed，不改任何其它配置。
#
# 验证命令：
#   bash switch.sh status    # 打印当前 proxy_pass 目标与两处计数
#   bash switch.sh to_idle   # 切到新版本（失败自动回滚）
#   bash switch.sh rollback  # 强制回滚到生产版本
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

log() { printf '[switch %s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '[switch ERROR] %s\n' "$*" >&2; exit 1; }

assert_boundary() {
    local ok=0 d t
    for d in ${ALLOWED_SITE_DOMAINS}; do [ "${SITE_DOMAIN}" = "${d}" ] && ok=1; done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单，拒绝执行"
    case "${VHOST_FILE}" in "${VHOST_DIR}"/*) ;; *) die "VHOST_FILE 路径非法" ;; esac
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${VHOST_FILE}" in *"${t}"*) die "命中禁用域名 token '${t}'（泊寓），拒绝执行" ;; esac
    done
    [ -f "${VHOST_FILE}" ] || die "vhost 文件不存在：${VHOST_FILE}"
    case "${WORKSPACE_ID}" in
    ''|*[!0-9a-fA-F-]*) die "WORKSPACE_ID 非法（空或格式错误），拒绝执行" ;;
esac
}

# ---- 反代容器存在性前置校验：名字错就不改 vhost，直接明确失败 ----
assert_nginx_container() {
    [ -n "${NGINX_CONTAINER:-}" ] || die "NGINX_CONTAINER 未配置：请在 env.sh 填反代容器全名（现场为 laradock-openresty-1）"
    command -v docker >/dev/null 2>&1 || die "docker 命令不可用，无法校验反代容器 ${NGINX_CONTAINER}"
    docker inspect "${NGINX_CONTAINER}" >/dev/null 2>&1 || die "反代容器 ${NGINX_CONTAINER} 不存在（docker inspect 失败），拒绝切换/回滚；请核对 NGINX_CONTAINER"
}

count_target() {
    grep -Fc "proxy_pass $1;" "${VHOST_FILE}" 2>/dev/null || true
}

count_all_proxy() {
    grep -Fc 'proxy_pass' "${VHOST_FILE}" 2>/dev/null || true
}

# 原子改写：临时文件 + 同目录 mv，避免 sed -i 的半写状态。
# 只匹配整串 "proxy_pass <upstream>;"，/api/ 与 / 两处同时替换，其它内容一律不动。
rewrite() {
    local from="$1" to="$2" tmp="${VHOST_FILE}.peer.$$" total good
    # 先在临时文件上完成替换与校验，确认无误再用 mv 原子覆盖目标文件。
    sed "s|proxy_pass ${from};|proxy_pass ${to};|g" "${VHOST_FILE}" > "${tmp}"
    total="$(grep -Fc 'proxy_pass' "${tmp}" || true)"
    good="$(grep -Fc "proxy_pass ${to};" "${tmp}" || true)"
    if [ "${total}" = "0" ] || [ "${total}" != "${good}" ]; then
        rm -f "${tmp}"
        return 1
    fi
    mv -f "${tmp}" "${VHOST_FILE}"
    log "proxy_pass 已切换：${from} -> ${to}（${good} 处）"
}

# nginx 语法校验 + 平滑 reload + 静态语义校验
post_check() {
    local expect="$1"
    ${NGINX_TEST_CMD} >/dev/null 2>&1 || { log "nginx -t 失败"; return 1; }
    ${NGINX_RELOAD_CMD} >/dev/null 2>&1 || { log "nginx reload 失败"; return 1; }
    [ "$(count_all_proxy)" = "$(count_target "${expect}")" ] || { log "proxy_pass 目标校验失败"; return 1; }
    grep -Eq 'listen[[:space:]]+80' "${VHOST_FILE}" || { log "listen 80 丢失"; return 1; }
    grep -Fq 'allow ' "${VHOST_FILE}" && grep -Fq 'deny all' "${VHOST_FILE}" || { log "CF 白名单丢失"; return 1; }
    grep -Fq 'no-store' "${VHOST_FILE}" || { log "no-store 丢失"; return 1; }
    return 0
}

backup_vhost() {
    mkdir -p "${BACKUP_DIR}"
    local backup="${BACKUP_DIR}/$(basename "${VHOST_FILE}").$(date '+%Y%m%d-%H%M%S')"
    cp -p "${VHOST_FILE}" "${backup}"
    log "已备份 vhost 到 ${backup}"
    printf '%s' "${backup}"
}

rollback() {
    local backup="${1:-}"
    log "开始回滚到 ${ACTIVE_WEB_UPSTREAM}"
    if rewrite "${IDLE_WEB_UPSTREAM}" "${ACTIVE_WEB_UPSTREAM}" && post_check "${ACTIVE_WEB_UPSTREAM}"; then
        log "回滚成功（反向 sed）"
        return 0
    fi
    if [ -n "${backup}" ] && [ -f "${backup}" ]; then
        cp -p "${backup}" "${VHOST_FILE}"
        if post_check "${ACTIVE_WEB_UPSTREAM}"; then
            log "回滚成功（备份原文恢复）"
            return 0
        fi
    fi
    die "回滚失败，请人工恢复 vhost：${VHOST_FILE}，备份目录 ${BACKUP_DIR}"
}

main() {
    local cmd="${1:-status}" backup=""
    assert_boundary
    case "${cmd}" in
        to_idle|rollback) assert_nginx_container ;;
    esac
    case "${cmd}" in
        status)
            log "proxy_pass 总数=$(count_all_proxy)，指向 ACTIVE(${ACTIVE_WEB_UPSTREAM})=$(count_target "${ACTIVE_WEB_UPSTREAM}")，指向 IDLE(${IDLE_WEB_UPSTREAM})=$(count_target "${IDLE_WEB_UPSTREAM}")"
            ;;
        to_idle)
            backup="$(backup_vhost)"
            if [ "$(count_target "${ACTIVE_WEB_UPSTREAM}")" != "$(count_all_proxy)" ]; then
                die "当前 vhost 并非全部指向 ACTIVE，拒绝切换（可能处于半切换状态）"
            fi
            if rewrite "${ACTIVE_WEB_UPSTREAM}" "${IDLE_WEB_UPSTREAM}" && post_check "${IDLE_WEB_UPSTREAM}"; then
                log "切换成功，当前由新版本（${IDLE_WEB_UPSTREAM}）承接流量"
            else
                log "切换失败，触发自动回滚"
                rollback "${backup}"
                die "切换未成功且已回滚，本次升级中止"
            fi
            ;;
        rollback)
            rollback ""
            ;;
        *) die "未知子命令：${cmd}（status|to_idle|rollback）" ;;
    esac
}

main "$@"
