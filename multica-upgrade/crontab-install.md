# Multica 蓝绿升级 cron 安装说明

适用：宿主机（有 docker / flock，DB 查询由脚本进 PG 容器执行，无需宿主机装 psql），脚本目录 `/www/laradock/multica-upgrade/`。
调度频率按维护人 2026-12-09 更正：**只保留每天凌晨 4:00 一条 `0 4 * * *`**，不再有每小时巡检与每 2 小时 recover 兜底。

## 1. 安装前检查

1. 已把 `env.sh.selfhosted` 拷为 `env.sh`（现场值已填），或拷 `env.sh.example` 后填完：`TARGET_IMAGE_TAG`、`NGINX_CONTAINER`、`BACKEND_CONTAINER`、`SQL_RUNTIME_STATUS`、`SQL_ACTIVE_RUNS`、`IDLE_WEB_UPSTREAM`、三道人工 gate（migration/schema/DB 备份）。`PG_CONTAINER`、`DAEMON_HOSTNAME` 留空即可，脚本分别从 docker ps、新 daemon 容器动态解析。
2. `SQL_RUNTIME_STATUS` / `SQL_ACTIVE_RUNS` 必须对照真实库结构填入；为空时 daemon 门禁和 cron 切流均拒绝执行。
3. `DATABASE_URL` 可留空（脚本从 `BACKEND_CONTAINER` 读取），也可在 `env.sh` 显式填写覆盖。
4. 确认镜像 tag 可被宿主机 `docker pull`。

## 2. 安装 crontab

执行 `crontab -e`，只加入以下一行（需有 docker 权限的用户）：

```cron
0 4 * * * cd /www/laradock/multica-upgrade; IDLE_WAIT=60 ./upgrade_cron.sh >> upgrade-cron.log 2>&1
```

说明：

- 拉目标 tag，镜像 ID 与 `.last-image-fp` 相同则空跑退出；不同才检查活跃 run，空闲（`IDLE_WAIT` 秒内归零）后调用 `upgrade.sh` 做蓝绿切换。
- 脚本先取 `.upgrade.lock` 的 `flock -n`，拿不到锁直接跳过；`upgrade.sh` 通过 `INHERIT_LOCK=1` 复用同一把锁。
- 切流后的旧 daemon 排空（`drain.sh drain_old --stop`，自适应等待）由 `upgrade.sh` 主流程保留，不受调度频率变更影响。
- 升级失败当日不再重试，下次尝试为次日 4:00；失败记忆 30 分钟退避仍在。
- 脚本自身也会写 `CRON_LOG_FILE`（`upgrade-cron.log`），shell 重定向是补充说明。

## 3. 安装后验证

```sh
crontab -l                       # 应只有一条 0 4 * * * 条目
cd /www/laradock/multica-upgrade
bash -n upgrade_cron.sh          # 语法检查
IDLE_WAIT=60 ./upgrade_cron.sh   # 无新镜像应打印“镜像 ID 未变化 … 空跑退出”
flock -n .upgrade.lock -c 'sleep 30' &   # 另开终端占锁
IDLE_WAIT=60 ./upgrade_cron.sh   # 应打印“已有升级持有锁 … 本轮跳过”
```

若巡检日志出现“DATABASE_URL/SQL_ACTIVE_RUNS 未配置”，说明必填前提未满足，脚本按保守口径跳过升级，不会切流。
