#!/bin/bash
set -e

# initdb 阶段在空卷上执行一次：建 multica 专用库/账号并装必需扩展。
# 用独立账号而非 POSTGRES_USER，避免和现成 postgres 的其他库共用超级用户。
# pgcrypto：001_init 裸 CREATE EXTENSION，缺了迁移直接失败。
# pg_trgm ：搜索索引依赖。pg_bigm/pg_cron 可选、有 fallback，不预装。
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" <<-EOSQL
    CREATE USER ${MULTICA_DB_USER} WITH PASSWORD '${MULTICA_DB_PASSWORD}';
    CREATE DATABASE multica OWNER ${MULTICA_DB_USER};
    \connect multica
    CREATE EXTENSION IF NOT EXISTS pgcrypto;
    CREATE EXTENSION IF NOT EXISTS pg_trgm;
EOSQL
