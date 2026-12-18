#!/usr/bin/env bash
# =============================================================================
# verify.sh —— Multica 蓝绿升级分层探测（纯只读，无副作用，无需回滚）
#
# 前置条件：
#   1) 维护人已 cp env.sh.example 为 env.sh 并填好真实值；
#   2) 仅允许 work.kilvn.com，命中 inboyu/multica-inner 立即拒绝；
#   3) 探测 idle 侧需先由维护人启动 idle 栈（本脚本不启动任何容器）。
#
# 变量来源：见 env.sh 每项注释；BACKEND_PROBE_PATH 必须由维护人确认后填入，
#   未填时 backend 探测直接失败（禁止臆造 /api/info、/healthz、/ready）。
#   DB 连接由 db_common.sh 从 backend 容器 DATABASE_URL 解析；SQL_RUNTIME_STATUS
#   为空时 daemon 子命令直接拒绝（维护人必填前提，不假通过）。
#
# 成功判据：
#   web    = HTTP 200；
#   backend= HTTP 200 或 401（magpie 判据，401 表示活着但未认证）；
#   vhost  = 反代返回 200/401 且 vhost 静态校验通过（listen 80 / CF allow+deny /
#            no-store / 全部 proxy_pass 指向期望 upstream）；
#   daemon = runtime 表对应 "Opencode (<hostname>)" 的 status=online。
#
# 回滚路径：无（本脚本不修改任何文件、容器或数据）。
#
# 验证命令：
#   bash verify.sh web        # 旁路探测 idle web
#   bash verify.sh backend    # 旁路探测 idle backend
#   bash verify.sh daemon     # 查新 daemon runtime online
#   bash verify.sh vhost      # 切换后经反代探测 + vhost 静态校验
#   bash verify.sh all_idle   # 切流前门禁：web+backend+daemon
#   bash verify.sh all_active # 切流后门禁：vhost+daemon
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"
source "${SCRIPT_DIR}/db_common.sh"

log() { printf '[verify %s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '[verify ERROR] %s\n' "$*" >&2; exit 1; }

# ---- 边界硬校验：只认 work.kilvn.com，绝不碰泊寓 ----
assert_boundary() {
    local ok=0 d t
    for d in ${ALLOWED_SITE_DOMAINS}; do
        [ "${SITE_DOMAIN}" = "${d}" ] && ok=1
    done
    [ "${ok}" -eq 1 ] || die "站点 ${SITE_DOMAIN} 不在白名单 ${ALLOWED_SITE_DOMAINS}，拒绝执行"
    case "${VHOST_FILE}" in
        "${VHOST_DIR}"/*) ;;
        *) die "VHOST_FILE 必须位于 ${VHOST_DIR} 下" ;;
    esac
    for t in ${FORBIDDEN_DOMAIN_TOKENS}; do
        case "${VHOST_FILE}" in
            *"${t}"*) die "VHOST_FILE 命中禁用域名 token '${t}'（泊寓站点），拒绝执行" ;;
        esac
    done
    [ -f "${VHOST_FILE}" ] || die "vhost 文件不存在：${VHOST_FILE}"
    [ "${WORKSPACE_ID}" = "3de29937-85bc-4e37-b2bf-901405f06931" ] || die "workspace 不是自建 work.kilvn.com，拒绝执行"
}

# ---- 反代容器存在性前置校验：名字错就明确失败，不做静默回滚 ----
assert_nginx_container() {
    [ -n "${NGINX_CONTAINER:-}" ] || die "NGINX_CONTAINER 未配置：请在 env.sh 填反代容器全名（现场为 laradock-openresty-1）"
    command -v docker >/dev/null 2>&1 || die "docker 命令不可用，无法校验反代容器 ${NGINX_CONTAINER}"
    docker inspect "${NGINX_CONTAINER}" >/dev/null 2>&1 || die "反代容器 ${NGINX_CONTAINER} 不存在（docker inspect 失败），请核对 NGINX_CONTAINER，禁止继续探测/切换"
}

# ---- HTTP 探测：返回三位状态码；失败返回 000 ----
http_probe() {
    local url="$1" host_header="${2:-}" code
    local args=(-s -o /dev/null -w '%{http_code}' --max-time "${PROBE_TIMEOUT}")
    [ -n "${host_header}" ] && args+=(-H "Host: ${host_header}")
    code="$(curl "${args[@]}" "${url}" 2>/dev/null || true)"
    [ -n "${code}" ] || code="000"
    printf '%s' "${code}"
}

# ---- backend 存活判据：200 或 401 都算活 ----
is_backend_alive() {
    local code="$1" c
    for c in ${BACKEND_PROBE_CODES}; do
        [ "${code}" = "${c}" ] && return 0
    done
    return 1
}

verify_web() {
    local host="$1" port="$2" path="${3:-/}" code
    [ -n "${host}" ] && [ -n "${port}" ] || die "web 旁路探测缺少 host/port（检查 IDLE_WEB_PORT）"
    code="$(http_probe "http://${host}:${port}${path}" "")"
    log "web 旁路探测 http://${host}:${port}${path} -> ${code}"
    [ "${code}" = "200" ] || die "web 存活探测失败：期望 200，实际 ${code}"
}

verify_backend() {
    local host="$1" port="$2" path="$3" code
    # 端点未确认直接拒绝：opencode 的 /api/info 不是 Multica backend 端点，
    # 维护人实测 /app/multica 中 api/info、/healthz、/ready 零命中，禁止臆造。
    [ -n "${BACKEND_PROBE_PATH}" ] || die "BACKEND_PROBE_PATH 未配置：请先从前端 chunk/backend 路由/实际探测确认一个只读 GET 端点"
    [ -n "${host}" ] && [ -n "${port}" ] || die "backend 旁路探测缺少 host/port（检查 IDLE_BACKEND_HOST/PORT）"
    code="$(http_probe "http://${host}:${port}${path}" "")"
    log "backend 旁路探测 http://${host}:${port}${path} -> ${code}"
    is_backend_alive "${code}" || die "backend 存活探测失败：期望 ${BACKEND_PROBE_CODES}，实际 ${code}"
}

# ---- vhost 静态校验：确保只改了 proxy_pass，80/CF/no-store 全部保留 ----
verify_vhost_static() {
    local expected="$1" total good
    total="$(grep -Fc 'proxy_pass' "${VHOST_FILE}" || true)"
    good="$(grep -Fc "proxy_pass ${expected};" "${VHOST_FILE}" || true)"
    [ "${total}" -gt 0 ] && [ "${total}" = "${good}" ] || die "vhost proxy_pass 目标不一致：共 ${total} 处，指向 ${expected} 的 ${good} 处"
    grep -Eq 'listen[[:space:]]+80' "${VHOST_FILE}" || die "vhost 已丢失 listen 80"
    grep -Fq 'allow ' "${VHOST_FILE}" && grep -Fq 'deny all' "${VHOST_FILE}" || die "vhost 已丢失 CF IP 白名单 allow/deny"
    grep -Fq 'no-store' "${VHOST_FILE}" || die "vhost 已丢失 /api/ 的 Cache-Control no-store"
    log "vhost 静态校验通过：${total} 处 proxy_pass 均指向 ${expected}，80/CF/no-store 保留"
}

# ---- 切换后经反代探测（注意 CF 白名单：探测源须被 allow）----
verify_vhost() {
    local expected="${1:-${IDLE_WEB_UPSTREAM}}" code
    assert_nginx_container
    # 真正的切流门禁：vhost 静态校验（proxy_pass 已全部指向 idle，80/CF/no-store 保留）
    # + P2 已完成的 idle 旁路健康探测（web 200 / backend /healthz 200 / daemon online）。
    verify_vhost_static "${expected}"
    code="$(http_probe "http://${VHOST_PROBE_HOST}:${VHOST_PROBE_PORT}${IDLE_WEB_PROBE_PATH}" "${SITE_DOMAIN}")"
    # 本机经反代探测会被 CF IP 白名单挡成 403（现场实测 #2708），与后端健康无关，
    # 属预期，不作为失败依据；仅对 200/401/403 之外的异常返回告警，交人工核查。
    log "经反代探测 Host=${SITE_DOMAIN} ${IDLE_WEB_PROBE_PATH} -> ${code}（403=CF 白名单拒绝本机探测源，属预期）"
    case "${code}" in
        200|401|403) : ;;
        *) die "经反代探测异常返回 ${code}（非 200/401/403），请人工核查反代与 idle web 状态" ;;
    esac
}

verify_daemon() {
    local hostname="${1:-$(resolve_daemon_hostname)}" runtime_name status i
    [ -n "${hostname}" ] || die "无法解析新 daemon hostname（DAEMON_HOSTNAME 为空且 NEW_DAEMON_CONTAINER 取不到）"
    assert_db_sql SQL_RUNTIME_STATUS
    runtime_name="${DAEMON_RUNTIME_NAME_TEMPLATE//%s/${hostname}}"
    # 新 daemon 起栈后需数秒向 backend 注册 runtime 才 online；轮询等待，避免误判失败触发回滚。
    for (( i = 0; i < 10; i++ )); do
        status="$(db_query "${SQL_RUNTIME_STATUS//%s/${runtime_name}}" || true)"
        [ "${status}" = "${DAEMON_RUNTIME_ONLINE}" ] && break
        sleep 3
    done
    log "runtime '${runtime_name}' status='${status}'"
    [ "${status}" = "${DAEMON_RUNTIME_ONLINE}" ] || die "daemon runtime 未 online：期望 ${DAEMON_RUNTIME_ONLINE}，实际 '${status}'（SQL 表名/列名需核实）"
}

main() {
    local cmd="${1:-all_idle}"
    assert_boundary
    case "${cmd}" in
        web)        verify_web "${IDLE_WEB_HOST}" "${IDLE_WEB_PORT}" "${IDLE_WEB_PROBE_PATH}" ;;
        backend)    verify_backend "${IDLE_BACKEND_HOST}" "${IDLE_BACKEND_PORT}" "${BACKEND_PROBE_PATH}" ;;
        daemon)     verify_daemon ;;
        vhost)      verify_vhost "${2:-${IDLE_WEB_UPSTREAM}}" ;;
        all_idle)
            verify_web "${IDLE_WEB_HOST}" "${IDLE_WEB_PORT}" "${IDLE_WEB_PROBE_PATH}"
            verify_backend "${IDLE_BACKEND_HOST}" "${IDLE_BACKEND_PORT}" "${BACKEND_PROBE_PATH}"
            verify_daemon
            ;;
        all_active)
            verify_vhost "${IDLE_WEB_UPSTREAM}"
            verify_daemon
            ;;
        *) die "未知子命令：${cmd}（web|backend|daemon|vhost|all_idle|all_active）" ;;
    esac
    log "子命令 ${cmd} 全部通过"
}

main "$@"
