# Multica daemon 容器：opencode CLI（执行 agent）+ multica CLI（连 Multica Server 领任务）
FROM ghcr.io/anomalyco/opencode:latest

ARG MULTICA_VERSION=0.14.1

# opencode 官方镜像基于 Alpine/musl；multica CLI 是 Go 静态二进制，直接下载解压。
# 架构按构建机 uname 动态判断（kiri builder 不注入 BuildKit TARGETARCH 预定义变量，写死 amd64 会在 arm64 机装错架构）。
# Alpine/musl 原生工具链：git/ssh 供 agent clone/push 私有库，node/npm 供 stdio MCP 与前端构建脚本，python3/rsync/openssl 供部署技能。
RUN apk add --no-cache curl tar git openssh-client rsync openssl nodejs npm python3 \
    && case "$(uname -m)" in \
         aarch64|arm64) ARCH=arm64 ;; \
         x86_64|amd64)  ARCH=amd64 ;; \
         *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;; \
       esac \
    && curl -fsSL "https://github.com/multica-ai/multica/releases/download/v${MULTICA_VERSION}/multica-cli-${MULTICA_VERSION}-linux-${ARCH}.tar.gz" -o /tmp/multica-cli.tar.gz \
    && mkdir -p /tmp/multica-cli \
    && tar -xzf /tmp/multica-cli.tar.gz -C /tmp/multica-cli \
    && find /tmp/multica-cli -type f -name multica -exec cp {} /usr/local/bin/multica \; \
    && chmod +x /usr/local/bin/multica \
    && rm -rf /tmp/multica-cli /tmp/multica-cli.tar.gz \
    && multica --version

# HiCar 本地 L0~L4 自测工具链（与 CI .github/workflows/build.yml、scripts/build_release.sh 同口径）。
# Alpine 3.24 用 clang/lld 提供 ld.lld、gcc/musl-dev 提供 cc、qemu-arm 提供 ARM32 用户态模拟
# （CI 在 Ubuntu 用 qemu-user-binfmt，对应 Alpine 的 qemu-arm）；sha256sum/tar/find/sort/xargs 镜像已自带。
RUN apk add --no-cache clang lld gcc musl-dev qemu-arm \
    && ln -sf /usr/bin/qemu-arm /usr/bin/qemu-arm-static

# daemon 的仓库注册表存的是 HTTPS URL（https://github.com/kilvn/oil-sentry.git），HTTPS clone 会因无凭据报 "could not read Username"。
# 全局改写成 SSH，复用挂载进 ~/.ssh 的 GitHub key（已实测 SSH clone 私有库成功）。
RUN git config --system 'url.git@github.com:.insteadOf' 'https://github.com/'

# 官方要求 daemon 以非 root 运行；opencode 的 user-level 配置必须在该用户的 $HOME 下展开 {env:}。
RUN adduser -D -u 1000 -h /home/multica multica \
    && mkdir -p /home/multica/.config/opencode /home/multica/.local/share/opencode /home/multica/.local/share/cortexkit /home/multica/multica_workspaces_container \
    && chown -R multica:multica /home/multica

# Rust 1.100.1 + clippy + ARM32 musl target（Alpine 自带 rust 1.96.1 低于 CI 口径，用 rustup 装 CI 同版）。
# 装在全局路径并在 USER multica 前授权，保证非 root agent 可读 rustup、可写 cargo registry。
ARG RUST_TOOLCHAIN=1.100.1
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --default-toolchain "$RUST_TOOLCHAIN" --profile minimal -c clippy \
    && rustup target add armv7-unknown-linux-musleabihf --toolchain "$RUST_TOOLCHAIN" \
    && rustup default "$RUST_TOOLCHAIN" \
    && chmod -R a+rX /usr/local/rustup /usr/local/cargo \
    && chown -R multica:multica /usr/local/cargo \
    && rustc --version && cargo --version && cargo clippy --version

COPY entrypoint.sh /usr/local/bin/multica-entrypoint.sh
RUN chmod +x /usr/local/bin/multica-entrypoint.sh

# 把私人配置写进 daemon 用户的 user-level opencode 目录：宪法两份常驻注入 + 定制插件。
# 必须在 USER multica 之前 COPY 并 --chown，保证非 root 可读；{env:} 插值只在 user-level 配置展开。
# 技能不再 COPY（oil-sentry-deploy 等在 Multica 平台维护、绑定 agent，改技能无需重建镜像）。
COPY --chown=multica:multica config/rules/ /home/multica/.config/opencode/rules/
COPY --chown=multica:multica config/plugins/ /home/multica/.config/opencode/plugins/
# Magic Context 插件固化进镜像层：npm spec 会装到 ~/.cache（非卷，重建即丢），改用 file:// 指向此处。
# 该目录不在卷内（compose 只单文件挂 opencode.jsonc/AGENTS.md），重建镜像后 node_modules 仍在。
COPY --chown=multica:multica config/magic-context.jsonc /home/multica/.config/cortexkit/magic-context.jsonc

ENV HOME=/home/multica
USER multica
WORKDIR /home/multica
# 以 multica 用户安装插件，保证运行时可读；--omit=optional 跳过 TUI 可选依赖（实测必需依赖 onnxruntime-web/quickjs 均在）
RUN cd /home/multica/.config/opencode \
    && npm init -y >/dev/null 2>&1 \
    && npm install --no-audit --no-fund --omit=optional @cortexkit/opencode-magic-context@0.49.150 @opencode-ai/plugin@1.19.6

ENTRYPOINT ["/usr/local/bin/multica-entrypoint.sh"]
