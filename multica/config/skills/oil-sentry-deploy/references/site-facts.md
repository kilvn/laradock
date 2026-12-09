# oil-sentry 部署现场基线（易变事实，部署前先刷新）

> 本文件是 `SKILL.md` 的附属。主机名/IP/hash 会随部署变化，部署当天用文中命令重新采集，不要照抄旧值。

## ssh 别名 ↔ hostname ↔ 角色（2026-11-20 实测）

| ssh 别名 | hostname | 角色 | 3101 | H5 静态目录 |
|---|---|---|---|---|
| `arm` | `master` | 源站 + 后端节点 | ✓ | ✓（openresty 读这份，唯一对外入口） |
| `arm-cc` | `arm` | 后端节点 | ✓ | ✓（有目录但无 vhost，openresty 不读） |
| `arm-xjp` | `node-xjp` | 后端节点 | ✓ | ✓（有目录但无 vhost，openresty 不读） |

- **H5 只发源站 `arm`**：三台仅 arm 有 `/www/laradock/nginx/sites/oil.kilvn.com.conf`，arm-cc/arm-xjp 的 80 端口是别的默认服务、不对外服务 oil 的 H5。

- 别名 `master` **无法解析**（ssh 会报 Could not resolve hostname），源站用 `arm`。
- 三台 ssh 都用 `~/.ssh/oraclecloud.key`，user=ubuntu，端口 22。
- 三台内网 IP：master(arm)=`100.100.50.50`、cc(arm-cc)=`100.100.50.51`、xjp(arm-xjp)=`100.100.50.53`；openresty upstream 轮询这三台的 3101。
- openresty 是 laradock docker 容器，`systemctl is-active openresty` 显示 inactive 属正常。
- 三台各起 `laradock-mariadb-1` 容器、`oil_price` 库 9 表、读本机 3306；root 密码从 `/www/laradock/.env` 的 `MYSQL_ROOT_PASSWORD` 读。
- 数据同步：master 跑 `job sync_all` 后串 `scripts/sync_db.sh`，把 6 张业务表灌给 .51/.53；订阅/推送/租约表各留本机。增量代码更新不涉及。
- 调度仅 master 用系统 crontab（5 条 job，`TZ=Asia/Shanghai`，`OIL_JOB_LEASE=1`），非三台 scheduler 进程。
- SSL 模式 Flexible（Full strict 会绕回 443 死循环）。

## 关键路径

- 仓库根（域名即仓库根）：`/www/wwwroot/oil.kilvn.com/`（三台各一份）
- openresty vhost：`/www/laradock/nginx/sites/oil.kilvn.com.conf`
  - `root /var/www/oil.kilvn.com/frontend/dist/build/h5;`（容器视角 = 宿主 `/www/wwwroot/oil.kilvn.com/frontend/dist/build/h5`）
- H5 产物：`/www/wwwroot/oil.kilvn.com/frontend/dist/build/h5/`（含 `index.html` + `assets/` + `static/`）
- H5 备份惯例：同级的 `h5.bak_YYYYMMDD_HHMMSS/`、`build.bak_YYYYMMDD_HHMMSS/`
- 后端二进制：`/www/wwwroot/oil.kilvn.com/backend/target/release/oil_sentry`（ARM aarch64，动态链接）
- systemd：`/etc/systemd/system/oil-sentry-api.service`
- 后端 env：`/www/wwwroot/oil.kilvn.com/backend/.env`（不进 git）
- 定时：`/www/wwwroot/oil.kilvn.com/.crontab` + `oil-sentry-scheduler.service`

## 采集当前入口 hash（部署前后对比用）

```bash
# 线上（源站 arm）
ssh -o BatchMode=yes arm 'grep -oE "index-[A-Za-z0-9_-]+\.(js|css)" /www/wwwroot/oil.kilvn.com/frontend/dist/build/h5/index.html | sort -u'
# 本地新产物
grep -oE 'index-[A-Za-z0-9_-]+\.(js|css)' $OIL_SENTRY_REPO/frontend/dist/build/h5/index.html | sort -u
```

2026-11-20 第9轮上线基线：
- 线上旧入口：`index-Bxr6yJw3.js` / `index-DiM7E6jD.css`
- 本地新入口：`index-qoboHVjF.js` / `index-JMQXcHeE.css`

## 验证命令

```bash
# 三台内网 health（服务器端 curl，绕开 mac SSL 问题）
for h in arm arm-cc arm-xjp; do ssh -o BatchMode=yes $h 'curl -s http://127.0.0.1:3101/api/v1/health'; done
# 带业务数据接口（确认真实数据、非假价）
ssh -o BatchMode=yes arm 'curl -s "http://127.0.0.1:3101/api/v1/prices/current" | head -c 200'
# CF 域名（openssl，mac curl 会 SSLv3 handshake failure）
printf 'GET /api/v1/health HTTP/1.1\r\nHost: oil.kilvn.com\r\nConnection: close\r\n\r\n' | openssl s_client -quiet -connect oil.kilvn.com:443 -servername oil.kilvn.com 2>/dev/null | tail -20
```

## Cloudflare Purge

- 必须 Purge Everything 让新 `index.html` 生效（首页 HTML 被缓存）。
- **无自动化凭证**：历史多次探测确认本地/服务器均无 CF token、无 wrangler/cfn、项目内无 purge 脚本、无环境变量。只能走 Cloudflare 控制台手动 Purge Everything（需用户操作或提供 token）。
- 拿到 token 后：`curl -X POST "https://api.cloudflare.com/client/v4/zones/<zone_id>/purge_cache" -H "Authorization: Bearer <token>" -H "Content-Type: application/json" -d '{"purge_everything":true}'`。

## 后端编译注意

- `SQLX_OFFLINE=true cargo build --release`（`.sqlx` 缓存随仓库）。
- 改过 `query!()` 结构 → 离线缓存 key 失配（记忆#1766）→ 恢复查询到原位置写法，或在线 `cargo sqlx prepare`。
- 三台 ARM aarch64，现场编译；本地 x86 二进制不可用。
- 改了源码（含新增测试函数）必须重编 release。
- 重启后 `systemctl is-active oil-sentry-api` + health 双重确认。

## 历史沿革

- `deploy/selfhost/README.md` 是早期"方案 Y"（云 Serverless MySQL + 3 台无状态读云库），**与现状不符**：现为每台本地 `oil_price` 库读本机（记忆#1706）。部署以本文件实测为准，README 仅作 scheduler/时区/备份背景参考。
- 上线顺序以记忆#1743 为准；私有化部署基于 master。
