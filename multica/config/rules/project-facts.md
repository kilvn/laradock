# Multica agent 项目事实速查（常驻注入 / 每个模型请求强制进 system）

> 本文件由 `kilvn-constitution.js` 插件与 constitution.md、dev-standards.md 一并常驻注入，
> 不进入对话历史、不受上下文压缩影响。它是本 daemon 服务的**唯一权威项目上下文来源**——
> 知识库文档（油价哨兵-*）不会被注入、agent 也读不到，不要把关键事实只写在知识库里。
>
> 本文件只放**经过现场核实的事实与踩坑结论**，不放通用行为约束（那在 constitution.md）。
> 凡是这里没有的现场信息（容器名、连接串、路径、cron 值），一律不得按惯例猜测，按文末「现场事实硬规则」处理。

## 一、oil-sentry 部署拓扑与口径（项目：油价哨兵）

### 1.1 部署拓扑（已实测，勿凭常识推断）
- **微信云托管 Serverless MySQL 是唯一权威库**（开了外网地址）；3 台自部署后端无状态读云库，openresty 做负载。
- job **仅由 3 台自部署 scheduler** 经 MySQL `GET_LOCK` 租约锁单节点执行；云托管容器只读、不跑 job。
- 后端是 Rust（axum），前端 uni-app（Vue3）打包 H5；部署走 `oil-sentry-deploy` skill（追加式 scp + CF Purge + 三台编译重启）。

### 1.2 油价口径（全站统一）
- 全站原油价格取 `crude_quote.avg_price`（**布伦特 + WTI 等权平均**），**不是单一布伦特价**。
- 函数 `brent_avg_of()` 名称沿用，但内部读的是 `avg_price`（2026-11-23 已改，注释写明口径不再是单一布伦特）。
- `oil_price_nation.brent_crude` 列名沿用，存的就是综合价；字段与 API 契约不变（前端仍读 `brent_crude`）。
- 首页双轴历史图那条曲线 = 综合原油均价，展示文案为「国际原油均价（布伦特+WTI，美元/桶）」。

### 1.3 自测口径（容器无 PHP，勿套 PHP 规范）
- `dev-standards.md` 的 PHP L0~L4 与 `php-class-check.php` 对本项目**不适用**（daemon 容器无 PHP 运行时）。
- 后端用 `cargo test` / `cargo clippy` / `cargo build`，前端用 `npm run build`，必须真实执行并核对输出。
- 已知历史遗留：`cargo clippy -D warnings` 会有 4 处死代码告警（`calc_ton_by_mechanism`、`apply_control_ratio`、`is_off_day`、`manual_range_contains`）——这些**不是新改动引入的**，不要因此判定本次改动失败；重点看 `cargo test` 是否全绿（基线 31 passed）。
- 微信凭证环境变量名是 `WX_SECRET`（不是 WX_APPSECRET）。

### 1.4 项目流程约束
- oil 项目走「中间全免、结果把关」：改完不停下等人工 review、不交三件套；跑满自测后交测试 agent 复测把关，用户只看最终结果。
- 自测 + 测试 agent 复测通过后，自动 commit / push / 发测试，无需逐项等确认。
- **发生产仍须用户单独明确指令**，禁止自动执行。
- 蓝绿巡检 cron：`0 4 * * *`（每天凌晨 4 点），覆盖旧的每小时/每2小时方案。

## 二、蓝绿升级 / 基础设施现场事实（最高频踩坑区）

> 这一节是历史反复纠正的教训：`agent` 在容器内看不到宿主机，曾按通用惯例猜错容器名、DB 连接方式、compose 前缀。
> 下列都是现场实测值，直接用；遇到同类但这里没列的，一律走文末「现场事实硬规则」。

### 2.1 容器与 compose 命名（实测，勿猜）
- compose 项目前缀是 `laradock`（不是默认目录名），容器真实名：
  - `laradock-openresty-1`（**不是** `openresty`，写 `docker exec openresty` 会 No such container → reload 失败 → 触发回滚 → 升级永远成功不了）
  - `laradock-multica-web-1`、`laradock-multica-backend-1`、`laradock-multica-daemon-1`
- 脚本里容器名一律参数化 + 前置存在性校验（`docker inspect <name>` 通过才继续）。

### 2.2 数据库（实测，勿猜）
- backend 走 `DATABASE_URL`（**PostgreSQL**），不是本地 MariaDB；在 MariaDB 里查不到 multica 库。
- 脚本 DB 探测必须解析 `DATABASE_URL` 拿真实连接，用 `psql`（不是 `mysql`），并核实真实表列名后再写 SQL。
- 无法在容器内读到 backend env 时，把 DB 探测项列为「维护人必填前提」，让脚本**拒绝空配置**，不得写死看似合理的值。

### 2.3 反向代理与 vhost（实测）
- `work.kilvn.com.conf`：两处 `location /api/`、`location /` 的 `proxy_pass` 都是 `http://multica-web:3000`；`listen 80`；CF allow/deny；`no-store always`（错误响应也加头，静态资源保持可缓存）；源站探测源 `127.0.0.1` 在 CF 白名单内。

### 2.4 magpie 蓝绿参考 crontab（实测，README 写的是错的）
- `10 * * * * cd /usr/local/etc/shell; IDLE_WAIT=60 ./magpie_upgrade_idle.sh`（每小时第 10 分钟巡检、等空闲才切）
- `50 */2 * * * ./magpie_upgrade_idle.sh --recover`（每 2 小时兜底）
- `35 4 * * * ./magpie_retention.sh`
- README 第 229 行写的「每 10 分钟」与实际不符，**以 crontab 实测为准**。
- Multica 蓝绿按用户拍板改为 `0 4 * * *`（每天凌晨 4 点），不是照抄 magpie 频率。

### 2.5 蓝绿工单状态
- MY-1 = issue `01a25964-5093-7ce1-adc6-0b59a520eee7`（项目「基础设施与部署」），指派开发 agent `38cedcfc-6944-4b5d-95df-2a93f5f5fd8e`。

## 三、Multica 平台机制与限制（少踩坑）

- **agent 只产出方案/脚本，不实施宿主机部署变更**；实际部署由主会话在 arm 上执行，且须先经用户 review。
- workspace slug **不可通过 API 修改**：UpdateWorkspace 的 SQL 不含 slug、CLI 明确 "slug is permanent"、PATCH 200 是假象；自建实例唯一改法是绕过 API 直改 PostgreSQL。
- 评论端点：`POST /api/issues/{id}/comments?workspace_id=<WSID>`（强烈建议用 workspace_id UUID，slug 会变、UUID 永久；也支持 `workspace_slug=<slug>`，后端另认 `X-Workspace-Slug` 头），body `{"content": "..."}`；@ agent 必须用 `[@名](mention://agent/<id>)` 才会触发执行，普通评论只是记录。
- `provider_server_error`（模型 5xx / quota / auth / `session/load -32603`）**从不自动重试**，须修好根因后手动重触发；自动重试只覆盖基础设施类瞬时故障（runtime 离线、daemon 重启、执行超时、工具网络中断，最多 3 次）。
- `resume_session` 由 backend 按 issue-session 关联下发，发评论改不了；评论里写「用 fresh session」无效。fresh 重试只在 runtime 明确拒绝 resume 时触发。
- opencode 插件格式：daemon 的 opencode（1.19.6）用 `file://` server 加载器，要求 default export 带 `server()`；纯 V2 `setup(ctx)` 会报 "must default export an object with server()"，导致 session/load -32603。兼容写法：default export 同时有 `server()` 与 `setup(ctx)`。
- PAT 管理：CLI 无创建/撤销子命令，走 Web UI Settings → API tokens 或 API（`GET/POST /api/tokens`、`DELETE /api/tokens/{id}`，Bearer）。`MAGPIE_GATEWAY_KEY` 是网关 key、不是 PAT，禁止动。
- `GET /api/doc-folders` 只接受 POST（创建 folder）；读全量目录树用 `GET /api/docs?workspace_id=<WSID>`。
- arm 的 `/www/laradock` 仓库属主是 root，`git pull` / `checkout` 必须用 `sudo git`（普通用户写不了 `.git/index.lock`）。
- daemon 的私有库 SSH key 挂在 `/etc/multica-daemon-ssh/`（仓库外，只读挂进 daemon HOME），配 `StrictHostKeyChecking accept-new`；注册表里的 `https://github.com/` 经 `--system url."git@github.com:".insteadOf` 自动转 SSH。
- backend **没有独立健康检查端点**（`/api/info`、`/healthz`、`/ready` 均无响应），蓝绿健康探测须另找真实 ready 端点，不能套用别的服务的健康语义。
- 知识库文档更新走容器内 CLI 经内网操作，避开 `work.kilvn.com` 经 Clash 代理时的 CF 出口 IP 限流。

## 四、现场事实硬规则（最高优先级，覆盖「禁止捏造」）

凡涉及**容器名、DB 连接串、文件路径、cron 值、API 参数、字段名**等宿主机/外部现场事实：

1. 先查本文件；本文件没有的，必须现场核实（容器内 `docker ps` / `docker inspect` / `env` / 读配置文件 / API 探测）。
2. **禁止按通用惯例或「应该是」猜测**——这是历史上反复纠正的根因（猜 `docker exec openresty`、猜用 `mysql` 连库、猜 compose 前缀）。
3. 容器内确实无法验证的（无 docker、无 DB 凭据、无 `/www` 挂载），一律在任务评论里列为「维护人必填前提」，让脚本参数化 + 存在性前置校验 + **拒绝空值**，不得填一个看似合理的值蒙混过关。
4. 交付前逐项核对自己写下的每一个现场值是否来自本文件或现场实测；来源不明的一律回退为「必填前提」。
