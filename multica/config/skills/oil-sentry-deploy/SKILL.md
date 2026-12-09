---
name: oil-sentry-deploy
description: 油价哨兵(oil-sentry)生产上线部署。用户说"发上去""上线""部署 oil-sentry""发到生产""oil.kilvn.com 发版"时触发。覆盖从 commit/push → 合 master → 从 master 打包 H5 → scp 追加式部署(旧hash兜底) → CF Purge → 后端 ARM 三台 release → 生产实测的完整链路。
dependencies:
  tools:
    - type: cli
      value: git
      description: 提交/合并/推送分支
    - type: cli
      value: ssh
      description: 连三台 ARM 节点部署与验证
    - type: cli
      value: npm
      description: 从 master 打包 H5 混淆产物
version: 1.0.0
---

# oil-sentry 生产上线部署

把 oil-sentry 的前后端改动发布到生产 `oil.kilvn.com`。**这是不可逆操作，必须先得到用户明确的"发上去/上线"指令才动手**；本 skill 被触发时若用户尚未确认范围与链路，先用 question 框确认"发哪些(前后端/仅前端/仅后端)"与"链路(完整/只commit)"。

> **容器内使用限制（Multica daemon 专用副本）**：本容器为无人值守任务执行器，无法弹出 question 交互框，
> 也没有宿主机本地仓库、npm/cargo 工具链与 SSH 私钥。本技能在容器内仅供参考，实际部署须由宿主机上
> 装了 oil-sentry 仓库与工具链的 opencode 实例执行；文中的 `$OIL_SENTRY_REPO` 指代宿主机本地仓库路径，
> 容器内不会被展开。

## 0. 铁律（违反会白屏或发错机器）

1. **上线顺序不可颠倒**（记忆#1743）：`commit+push 开发分支 → 合 origin/master → push master → 从 master 打包 H5 → scp 部署 → 后端三台 release → 生产实测`。禁止在开发分支打包直接 scp 上线而代码没合入 master；私有化部署基于 master。
2. **H5 追加式部署，禁止删旧 hash 文件**（记忆#1747）：CF 会缓存首页 HTML，缓存期内它仍写死引用旧入口 hash。先把新 `assets/*` 追加进去、**保留所有旧 hash 文件**，再 Purge CF；确认缓存刷新后旧文件可留着（目录本就有多套旧 hash 共存），绝不边部署边 `rm`。
3. **ssh 别名与 hostname 错位**：别名 `arm` → 实际 hostname=`master`（源站节点，openresty + H5 静态目录在此）；别名 `arm-cc` → hostname=`arm`；别名 `arm-xjp` → hostname=`node-xjp`。别名 `master` **无法解析**，不要 ssh master。三台都跑后端 3101 + 都有一份仓库。
4. **三台是 ARM aarch64**，本地是 x86_64：不能 scp 本地编译的二进制。每台节点自带 rustc，现场编译（或一台编译后 scp 给另两台同架构节点）。
5. **mac 自带 curl 经 CF 的 oil.kilvn.com 会 SSL 握手失败**（记忆#1751）：只读验证用 `openssl s_client -quiet -connect oil.kilvn.com:443 -servername oil.kilvn.com` 直发原始 HTTP，或在三台服务器内部用 curl 验证。

## 1. 部署拓扑（现场实测 2026-11-20）

| 项 | 值 |
|---|---|
| 域名 | `oil.kilvn.com`，CF 橙云（边缘终止 TLS）→ 源站 master openresty 80 明文，SSL Flexible |
| 源站节点 | ssh 别名 `arm`（hostname=master），**唯一有 `oil.kilvn.com.conf` vhost、唯一对外 Web 入口**；openresty 是 laradock docker 容器（非 systemd） |
| openresty vhost | `/www/laradock/nginx/sites/oil.kilvn.com.conf`，`root /var/www/oil.kilvn.com/frontend/dist/build/h5`（宿主 `/www/wwwroot/oil.kilvn.com/frontend/dist/build/h5`） |
| 仓库根 | `/www/wwwroot/oil.kilvn.com`（域名即仓库根，后端/H5/部署脚本都在此；三台各一份） |
| 后端节点 | `arm` / `arm-cc` / `arm-xjp`（hostname 见铁律3），各跑 `oil_sentry` 于 `0.0.0.0:3101`，各建 `oil_price` 库读本机 |
| 后端二进制 | `/www/wwwroot/oil.kilvn.com/backend/target/release/oil_sentry`（ARM aarch64） |
| systemd 服务 | `oil-sentry-api.service`（`/etc/systemd/system/`），`WorkingDirectory=/www/wwwroot/oil.kilvn.com/backend`，`EnvironmentFile=backend/.env`，`ExecStart=.../target/release/oil_sentry`，TZ=Asia/Shanghai |
| 后端 .env | `backend/.env`（不进 git）：DATABASE_URL / HOST / PORT / SUB_ENTRY_ENABLED / SUB_AD_REQUIRED / OIL_JOB_LEASE / WX_SEND_MODE / WX_APPID / WX_SECRET / WX_TEMPLATE_ID |
| 定时 scheduler | 三台都跑，靠 `OIL_JOB_LEASE=1` + DB 租约锁去重；必须在项目根启动（读相对 `.crontab`） |
| health | `GET http://127.0.0.1:3101/api/v1/health` → `{"code":0,"message":"ok",...}` |
| 本地 dev | vite proxy `/api` → `https://oil.kilvn.com`，端口 5180 |

更细的路径/基线 hash/历史沿革见 `references/site-facts.md`。

## 2. 上线顺序（每步精确命令）

### 步骤 1 — commit + push 开发分支

前置：`git fetch origin`，确认基线。按宪法 R7，必须用户明确"提交/发上去"后才 commit。提交信息 `feat:`/`chore:` + 中文描述。

```bash
cd $OIL_SENTRY_REPO
git fetch origin
git add -A && git commit -m "feat: <中文描述>"
git push -u origin <分支名>
```

### 步骤 2 — 合 master 并推送

```bash
git checkout master
git merge --no-ff <分支名> -m "merge: 合并<说明>到 master"
git push origin master
```

### 步骤 3 — 从 master 打包 H5

```bash
cd $OIL_SENTRY_REPO/frontend
npm run gen:care          # 关怀模式字号规则，确认 184 条
npm run build:h5:obf       # 混淆构建，确认 BUILD_EXIT=0
# 产物在 dist/build/h5/；记录 index.html 里的入口 hash（grep -oE 'index-[A-Za-z0-9_-]+\.(js|css)'）
```

### 步骤 4 — scp 追加式部署 H5（保留旧 hash）

```bash
LOCAL=$OIL_SENTRY_REPO/frontend/dist/build/h5
REMOTE=/www/wwwroot/oil.kilvn.com/frontend/dist/build/h5

# 4a. 源站节点：备份当前 h5 目录（惯例 .bak_YYYYMMDD_HHMMSS）
ssh -o BatchMode=yes arm "cd /www/wwwroot/oil.kilvn.com/frontend/dist/build && cp -a h5 h5.bak_\$(date +%Y%m%d_%H%M%S)"

# 4b. 追加新 assets + 新 index.html（关键：只 cp 覆盖/新增，绝不 rm 旧 hash）
ssh -o BatchMode=yes arm "mkdir -p $REMOTE/assets"
scp -o BatchMode=yes $LOCAL/assets/* arm:$REMOTE/assets/
scp -o BatchMode=yes $LOCAL/index.html arm:$REMOTE/index.html
# static 目录若有新增也同步：scp -r $LOCAL/static/* arm:$REMOTE/static/

# 4c. 只有源站 arm 有 oil.kilvn.com.conf vhost 对外服务；arm-cc/arm-xjp 只是后端节点，
#     它们的 H5 目录不被 openresty 使用，无需部署 H5（确认过三台仅 arm 有该 vhost）。
```

### 步骤 5 — Purge Cloudflare 缓存（无自动化，需手动）

CF 缓存首页 HTML，必须 Purge Everything 让新 index.html 生效。历史多次确认本地/服务器均**无 CF token、无 wrangler/cfn、项目内无 purge 脚本**——**只能走 Cloudflare 控制台手动 Purge Everything**。Purge 前旧 hash 文件仍在（追加式），所以即使短暂延迟，旧 HTML 也不会白屏。

拿到 token 后可用 API（否则控制台）：
```bash
curl -X POST "https://api.cloudflare.com/client/v4/zones/<zone_id>/purge_cache" \
  -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \
  -d '{"purge_everything":true}'
```

### 步骤 6 — 后端三台 release（ARM 现场编译 + 重启）

三台各自：分发最新源码 → 现场编译 → 备份旧二进制 → 替换 → 重启服务 → health 验证。

**关键：服务器无 git 私钥，不能用 `git reset --hard origin/master`**。历史实测做法是本地 `git archive origin/master` 导出干净 tree（不含 .git），scp 到三台解包覆盖源码；`.env` 和 `target/` 不在 git 树里，不会被覆盖。本次第9轮无 DDL（纯代码改动），增量更新无需重新建库导表。

```bash
# 6a. 本地导出干净 master tree
TMPDIR="/tmp/opencode"
cd $OIL_SENTRY_REPO
git archive --format=tar origin/master -o "$TMPDIR/oil-sentry-master.tar"

# 6b. 三台分发源码 + 现场编译 + 重启（.env/target 不受影响）
for h in arm arm-cc arm-xjp; do
  scp -o BatchMode=yes "$TMPDIR/oil-sentry-master.tar" $h:/tmp/oil-sentry-master.tar
  ssh -o BatchMode=yes $h 'bash -s' <<'"'"'EOS'"'"'
set -e
cd /www/wwwroot/oil.kilvn.com
tar xf /tmp/oil-sentry-master.tar            # 覆盖源码；保留 .env、target/、库
cd backend
export SQLX_OFFLINE=true                      # .sqlx 缓存随仓库；query! 改结构会 key 失配(记忆1766)
cargo build --release                         # aarch64 现场编译
cp -a target/release/oil_sentry target/release/oil_sentry.bak_$(date +%Y%m%d_%H%M%S)
sudo systemctl restart oil-sentry-api
sleep 2
systemctl is-active oil-sentry-api
curl -s http://127.0.0.1:3101/api/v1/health
EOS
done
```

- **首次部署 / 有 DDL 变更时**才需先建库导表（9 表 / schema.sql + migrate_v2_subscription.sql + seed_2020_to_2026.sql），顺序「先建库导表 → 再编译」（`query!()` 编译期宏要表存在）。本次增量跳过。
- 编译用 apt 版 rustc/cargo 1.93.1，`CARGO_HOME=/www/wwwroot/oil.kilvn.com/.cargo`（USTC 镜像），`DATABASE_URL=mysql://root:<laradock/.env的MYSQL_ROOT_PASSWORD>@127.0.0.1:3306/oil_price`。
- master 用系统 crontab（5 条 job，`OIL_JOB_LEASE=1` 租约锁，仅 master 跑），增量代码更新不影响 crontab，无需改。

### 步骤 7 — 生产实测

```bash
# 三台内网 health（服务器端，绕开 mac curl SSL 问题）
for h in arm arm-cc arm-xjp; do
  echo "=== $h ==="
  ssh -o BatchMode=yes $h 'curl -s http://127.0.0.1:3101/api/v1/health'
done

# CF 域名接口（用 openssl，mac curl 会 SSL 握手失败）
printf 'GET /api/v1/health HTTP/1.1\r\nHost: oil.kilvn.com\r\nConnection: close\r\n\r\n' \
  | openssl s_client -quiet -connect oil.kilvn.com:443 -servername oil.kilvn.com 2>/dev/null | tail -20

# 浏览器打开 https://oil.kilvn.com/ 走查改动点；dev server 回归时记得 reload+ignoreCache（记忆#1756/1757）
```

## 3. 坑清单

- 不要删旧 hash assets（缓存期白屏）；追加式部署 + Purge。
- 别名 `master` 不存在，源站是 `arm`；hostname 与别名错位。
- 三台 ARM，别 scp x86 二进制；现场编译。
- 服务器无 git 私钥，后端代码分发用本地 `git archive origin/master` + scp，不要服务器 `git reset`。
- mac curl 经 CF SSL 握手失败 → openssl s_client 或服务器端 curl。
- CF Purge 无自动化凭证，只能控制台手动 Purge Everything。
- SQLx `query!` 改结构会导致离线缓存 key 失配（记忆#1766）→ 恢复查询写法或在线 prepare；编译顺序「先建库导表再编译」，首次部署才需导表。
- systemd TZ 必须 Asia/Shanghai，否则 crontab 触发错 8 小时；调度仅 master 用系统 crontab（5 条，`OIL_JOB_LEASE=1`）。
- scheduler 必须在项目根启动（读相对 `.crontab`）。
- 改了源码（含新增测试函数）后要重编 release，否则二进制是旧的。
- 密钥字段是 `WX_SECRET`（wx.rs 实读），不是 `.env.example` 里误写的 `WX_APPSECRET`。
