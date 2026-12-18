#!/usr/bin/env bash
# =============================================================================
# db_common.sh —— Multica backend DATABASE_URL 解析与只读查询（共享函数）
# 被 verify.sh / drain.sh / upgrade_cron.sh source；本文件只定义函数，不执行查询。
#
# 现场事实：backend 容器用 DATABASE_URL 连接数据库，本地 MariaDB 没有 multica 库。
# 因此连接信息从 backend 容器 env 读取（或 env.sh 显式写 DATABASE_URL 覆盖），
# postgresql 用 psql、mysql/mariadb 用 mysql；绝不写死 mysql -h 连错库。
#
# 【维护人必填前提】SQL_RUNTIME_STATUS / SQL_ACTIVE_RUNS 的表名、列名、状态值
# 必须对照真实库结构填入；agent 容器无 docker/DB 客户端，无法实地核实，不臆造。
# =============================================================================

DB_URL_LOADED=0

db_die() { printf '[db ERROR] %s\n' "$*" >&2; exit 1; }

# URL 百分号解码（密码含 %40/%3A 等场景）；'+' 不转空格，避免误改密码。
url_decode() {
    local s="$1" out="" i c hex
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        if [ "${c}" = "%" ]; then
            hex="${s:i+1:2}"
            case "${hex}" in
                [0-9A-Fa-f][0-9A-Fa-f]) out+="$(printf "\\x${hex}")" ;;
                *) out+="${c}" ;;
            esac
            (( i += 2 ))
        else
            out+="${c}"
        fi
    done
    printf '%s' "${out}"
}

# 解析 scheme://user:pass@host:port/dbname?query -> DB_TYPE/DB_HOST/DB_PORT/DB_USER/DB_PASS/DB_NAME
parse_database_url() {
    local url="$1" rest userinfo="" hostpart dbpart=""
    case "${url}" in
        postgresql://*|postgres://*) DB_TYPE="postgresql" ;;
        mysql://*|mariadb://*)       DB_TYPE="mysql" ;;
        *) db_die "DATABASE_URL scheme 不支持：${url%%://*}（仅 postgresql/mysql）" ;;
    esac
    rest="${url#*://}"
    rest="${rest%%\?*}"
    case "${rest}" in
        *@*) userinfo="${rest%%@*}"; rest="${rest#*@}" ;;
    esac
    case "${rest}" in
        */*) dbpart="${rest#*/}"; hostpart="${rest%%/*}" ;;
        *)   hostpart="${rest}" ;;
    esac
    case "${hostpart}" in
        ''|\[*) db_die "DATABASE_URL 主机部分为空或 IPv6 字面量暂不支持：${hostpart}" ;;
    esac
    DB_HOST="${hostpart%%:*}"
    DB_PORT="${hostpart#*:}"
    [ "${DB_PORT}" != "${hostpart}" ] || DB_PORT=""
    if [ -z "${DB_PORT}" ]; then
        if [ "${DB_TYPE}" = "postgresql" ]; then DB_PORT="5432"; else DB_PORT="3306"; fi
    fi
    DB_USER="" ; DB_PASS=""
    if [ -n "${userinfo}" ]; then
        DB_USER="$(url_decode "${userinfo%%:*}")"
        if [ "${userinfo}" != "${userinfo#*:}" ]; then
            DB_PASS="$(url_decode "${userinfo#*:}")"
        fi
    fi
    DB_NAME="$(url_decode "${dbpart}")"
    [ -n "${DB_NAME}" ] || db_die "DATABASE_URL 缺少库名"
}

# 优先用 env.sh 显式 DATABASE_URL；否则从 backend 容器 env 读取。只读取一次。
load_database_url() {
    local url=""
    [ "${DB_URL_LOADED}" -eq 1 ] && return 0
    if [ -n "${DATABASE_URL:-}" ]; then
        url="${DATABASE_URL}"
    else
        [ -n "${BACKEND_CONTAINER:-}" ] || db_die "DATABASE_URL 与 BACKEND_CONTAINER 均为空：请填其一"
        command -v docker >/dev/null 2>&1 || db_die "docker 命令不可用，无法从 ${BACKEND_CONTAINER} 读取 DATABASE_URL"
        docker inspect "${BACKEND_CONTAINER}" >/dev/null 2>&1 || db_die "backend 容器 ${BACKEND_CONTAINER} 不存在（docker inspect 失败），请核对容器名"
        url="$(docker exec "${BACKEND_CONTAINER}" printenv DATABASE_URL 2>/dev/null || true)"
    fi
    [ -n "${url}" ] || db_die "DATABASE_URL 为空：请在 env.sh 显式填，或确认 backend 容器内存在该环境变量"
    parse_database_url "${url}"
    DB_URL_LOADED=1
}

# 必填 SQL 前置校验：空值立即拒绝，避免把空查询结果误判成「就绪」。
assert_db_sql() {
    local name
    for name in "$@"; do
        [ -n "${!name:-}" ] || db_die "必填 SQL 变量 ${name} 为空：必须对照真实库结构填入（禁止臆造表名/状态值），拒绝假通过"
    done
}

# 解析 PG 容器名：优先用 env.sh 显式 PG_CONTAINER（若确实可访问）；否则从
# docker ps 动态解析含 postgres 的运行容器。现场实测：写死 laradock-postgresql-1
# 在宿主机并不存在（首轮备份用动态解析才成功），故不能只依赖写死值。
resolve_pg_container() {
    local c="${PG_CONTAINER:-}"
    if [ -n "${c}" ] && command -v docker >/dev/null 2>&1 && docker exec "${c}" true >/dev/null 2>&1; then
        printf '%s' "${c}"
        return 0
    fi
    command -v docker >/dev/null 2>&1 || db_die "docker 命令不可用，无法动态解析 PG 容器"
    c="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -i postgres | head -1)"
    [ -n "${c}" ] || db_die "PG_CONTAINER 未配置且无法从 docker ps 动态解析（无含 postgres 的运行容器）"
    docker exec "${c}" true >/dev/null 2>&1 || db_die "动态解析到的 PG 容器 ${c} 不可访问"
    printf '%s' "${c}"
}

# 只读查询：postgresql->容器内 psql，mysql/mariadb->mysql；密码不进命令行参数。
# 【现场事实】宿主机无 psql 客户端，且 DATABASE_URL 的 host 是 compose 服务名
# （如 postgresql），宿主机解析不到。因此 postgresql 查询必须进 PG 容器执行，
# 容器内走 unix local socket（不带 -h），密码用 docker exec -e PGPASSWORD 注入。
# PG 容器名由 resolve_pg_container 动态解析，不写死具体容器名。
db_query() {
    local sql="$1" pg=""
    load_database_url
    case "${DB_TYPE}" in
        postgresql)
            pg="$(resolve_pg_container)"
            docker exec -e PGPASSWORD="${DB_PASS}" "${pg}" \
                psql -U "${DB_USER}" -d "${DB_NAME}" -t -A -c "${sql}"
            ;;
        mysql)
            command -v mysql >/dev/null 2>&1 || db_die "缺少 mysql 客户端，无法查询 MySQL/MariaDB（DB_TYPE=${DB_TYPE}）"
            MYSQL_PWD="${DB_PASS}" mysql -h "${DB_HOST}" -P "${DB_PORT}" -u "${DB_USER}" "${DB_NAME}" -N -B -e "${sql}"
            ;;
        *) db_die "未知 DB_TYPE=${DB_TYPE}" ;;
    esac
}

# 活跃 run 数；查询失败/非数字返回 -1，调用方据此保守跳过切流或退役。
get_active_runs() {
    local n
    assert_db_sql SQL_ACTIVE_RUNS
    n="$(db_query "${SQL_ACTIVE_RUNS}" 2>/dev/null || true)"
    case "${n}" in
        ''|*[!0-9]*) printf '%s' '-1' ;;
        *) printf '%s' "${n}" ;;
    esac
}

# 供 cron 做「无法确认就不切流」的软判断（不退出进程）。
db_config_ok() {
    [ -n "${SQL_ACTIVE_RUNS:-}" ] || return 1
    [ -n "${DATABASE_URL:-}" ] || [ -n "${BACKEND_CONTAINER:-}" ] || return 1
    return 0
}

# 解析新 daemon hostname：env.sh 显式填 DAEMON_HOSTNAME 优先；留空时从
# NEW_DAEMON_CONTAINER 容器内 docker exec hostname 动态取（新容器 hostname =
# 容器 ID 前 12 位，与 runtime 名 "Opencode (%s)" 括号内容一致，已现场实测）。
# idle daemon 起栈后才知道 hostname，故支持动态解析，避免两段式人工回填。
resolve_daemon_hostname() {
    local h="${DAEMON_HOSTNAME:-}"
    [ -z "${h}" ] || { printf '%s' "${h}"; return 0; }
    [ -n "${NEW_DAEMON_CONTAINER:-}" ] || db_die "DAEMON_HOSTNAME 为空且 NEW_DAEMON_CONTAINER 未配置，无法解析新 daemon hostname"
    command -v docker >/dev/null 2>&1 || db_die "docker 命令不可用，无法从 ${NEW_DAEMON_CONTAINER} 取 hostname"
    docker exec "${NEW_DAEMON_CONTAINER}" true >/dev/null 2>&1 || db_die "新 daemon 容器 ${NEW_DAEMON_CONTAINER} 不存在或不可访问，无法取 hostname"
    h="$(docker exec "${NEW_DAEMON_CONTAINER}" hostname 2>/dev/null || true)"
    case "${h}" in
        ''|*[!a-zA-Z0-9]*) db_die "从 ${NEW_DAEMON_CONTAINER} 取到的 hostname 非法：'${h}'" ;;
    esac
    printf '%s' "${h}"
}
