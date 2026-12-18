#!/usr/bin/env python3
# gen_peer_compose.py —— 从 active docker-compose.yml 原样抽取 multica 三服务，
# 生成 idle 栈 docker-compose.peer.yml。
# 目的：DATABASE_URL 等含敏感变量的整行必须原样保留（工具显示层会脱敏，
# 手写会污染），所以只做确定性文本替换，绝不重新拼装 environment。
# 纯标准库、不联网、不猜值。放置于 laradock/multica-upgrade/，ROOT 自动推导。
import re, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "docker-compose.yml"
DST = ROOT / "docker-compose.peer.yml"

raw = pathlib.Path(SRC).read_text()
lines = raw.split("\n")

def extract(name):
    start = None
    for i, l in enumerate(lines):
        if re.match(r"^    " + re.escape(name) + r":\s*$", l):
            start = i
            break
    if start is None:
        sys.exit("service not found: " + name)
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if re.match(r"^    [A-Za-z0-9_-]+:\s*$", lines[j]):
            end = j
            break
    return "\n".join(lines[start:end])

def transform(name, block):
    out = block
    # 容器全名显式指定（idle project=laradock-peer，容器 laradock-peer-multica-*-1）
    out = out.replace("    " + name + ":\n",
                      "    " + name + ":\n      container_name: laradock-peer-" + name + "-1\n", 1)
    # 端口：idle 专用宿主机端口，避开 active 13000/18080
    out = out.replace("${MULTICA_BIND}:${MULTICA_WEB_PORT}:3000", "127.0.0.1:13001:3000")
    out = out.replace("${MULTICA_BIND}:${MULTICA_BACKEND_PORT}:8080", "127.0.0.1:18081:8080")
    # idle web 必须连 idle backend 别名，不能打 active backend
    out = out.replace("REMOTE_API_URL=http://multica-backend:8080",
                      "REMOTE_API_URL=http://multica-backend-peer:8080")
    # daemon 三个持久卷改 idle 独立卷（只改 volume 的 source，不动 target 路径）
    for old, new in [("multica_daemon_home", "laradock_peer_daemon_home"),
                     ("multica_workspaces", "laradock_peer_workspaces"),
                     ("multica_opencode_data", "laradock_peer_opencode_data"),
                     ("multica_cortexkit_data", "laradock_peer_cortexkit_data")]:
        out = re.sub(r"(?m)^(\s*- )" + re.escape(old) + r":", r"\1" + new + ":", out)
    # backend 的 depends_on <db服务> 跨 compose project 不可解析，移除整块
    # （active 已在跑 = DB 已就绪）。用正则匹配，避免写死服务名被显示层脱敏。
    out = re.sub(r"\n      depends_on:\n        [^\n]+:\n          condition: service_healthy", "", out, count=1)
    # networks 段：backend/web 加 idle 别名（切流 proxy_pass 目标），daemon 无别名。
    # daemon 还需等 multica-init 把三个新卷 chown 成 uid1000 后再启动，
    # 否则 entrypoint 写 .multica 临时配置会 permission denied 崩溃（首跑实测）。
    net = "      networks:\n        - backend"
    if name == "multica-web":
        net = "      networks:\n        backend:\n          aliases:\n            - multica-web-peer"
    elif name == "multica-backend":
        net = "      networks:\n        backend:\n          aliases:\n            - multica-backend-peer"
    elif name == "multica-daemon":
        out = out.replace("      depends_on:\n        - multica-backend\n",
                          "      depends_on:\n        multica-backend:\n          condition: service_started\n        multica-init:\n          condition: service_completed_successfully\n")
    out = out.replace("      networks:\n        - backend", net)
    return out

peer = ["### Multica 蓝绿 idle 栈（project=laradock-peer，与 active 并行）",
      "# 由 multica-upgrade/gen_peer_compose.py 从 docker-compose.yml 原样抽取生成；",
      "# 含敏感变量的 environment 整块原样保留，禁止手改本文件的凭据行。",
      "# 启动：sudo docker compose -p laradock-peer -f docker-compose.peer.yml up -d",
      "services:"]
for svc in ("multica-backend", "multica-web", "multica-daemon"):
    peer.append(transform(svc, extract(svc)))

# 一次性 init 容器：把 idle 三个全新卷 chown 成 uid1000:1000。
# 根因：全新 named volume 挂载时宿主机是 root:root 755，daemon 以 USER multica(uid1000)
# 运行且 entrypoint 无 chown，写 /home/multica/.multica/.config-*.tmp 会 permission denied
# 崩溃退出（首跑实测）。active 老卷 _data 已是 1000:1000 故正常。
# 注意 chown 的是卷挂载目标目录本身（卷直接挂在 .multica / workspaces / opencode），
# 不是卷内子目录。daemon 用 depends_on: service_completed_successfully 等它完成。
peer += [
    "    multica-init:",
    "      image: alpine:3",
    "      user: \"0:0\"",
    "      command: [\"sh\", \"-c\", \"chown -R 1000:1000 /home/multica/.multica /home/multica/multica_workspaces_container /home/multica/.local/share/opencode /home/multica/.local/share/cortexkit\"]",
    "      volumes:",
    "        - laradock_peer_daemon_home:/home/multica/.multica",
    "        - laradock_peer_workspaces:/home/multica/multica_workspaces_container",
    "        - laradock_peer_opencode_data:/home/multica/.local/share/opencode",
    "        - laradock_peer_cortexkit_data:/home/multica/.local/share/cortexkit",
    "      restart: \"no\"",
]

peer += ["networks:", "  backend:", "    name: laradock_backend", "    external: true",
       "volumes:", "  laradock_peer_daemon_home:", "  laradock_peer_workspaces:",
       "  laradock_peer_opencode_data:", "  laradock_peer_cortexkit_data:"]

pathlib.Path(DST).write_text("\n".join(peer) + "\n")
print("generated:", DST, "| lines:", len(peer))
