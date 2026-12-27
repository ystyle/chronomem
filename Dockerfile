# chronomem — 生产镜像（产物打包）
# 构建策略：宿主工具链产出静态链接二进制（cjpm build，--static，无 libcangjie-runtime 依赖），
# 镜像内不重编译——容器里没有仓颉工具链，也不该有。
# 基础镜像 archlinux：与宿主编译环境 glibc 一致，避免 GLIBC 符号缺失；
# 时区数据（自然窗口日历）+ CA 证书（LLM TLS）一并安装；
# badgercj 2.4.0 起 io_uring 走 libc syscall 直连，镜像不再需要 liburing。
# curl 供 HEALTHCHECK 使用。
FROM archlinux:latest

# 非 root 运行（生产安全）：uid 1000 与宿主数据目录属主（ystyle）对齐，卷可写
RUN useradd -u 1000 -m app \
    && pacman -Syu --noconfirm --needed tzdata ca-certificates curl \
    && rm -rf /var/cache/pacman/pkg

WORKDIR /app

# 静态链接的 chronomem.cli（--static，无 libcangjie-runtime 依赖）
COPY target/release/bin/chronomem.cli /app/chronomem.cli

# Web 控制台的样式在编译期由 @EmbedString 嵌入二进制，镜像里不需要 public/。
# （此前 COPY public/css 进来，配合运行时相对 cwd 的 serveStatic；那个组合
#   一旦有人从别的工作目录启动就白屏，现在整条依赖已经去掉。）

# 数据目录（compose 挂载卷 $HOME/.chronolog：tsdb 时序库 + 类型注册表）
RUN mkdir -p /home/app/.chronolog && chown -R app:app /home/app/.chronolog /app

USER app
ENV HOME=/home/app

# MCP 与 Web 控制台同端口（UI 占根路径，MCP 挂 /mcp）
EXPOSE 8900

# 优雅关闭：SIGTERM → 停后台执行器 → flush memtable 落盘 → exit(0)
# （服务侧 registerSignalShutdown 已实现；compose 里配 stop_grace_period 给落盘留时间）
STOPSIGNAL SIGTERM
# 健康检查探 /mcp 而非 /：
# ① `/` 是 UI 路径，每次请求都会创建一个 UI 会话（持有一整棵渲染树）。
#    Docker 默认 30s 一次探活 → 每 30s 泄漏一个会话，长期运行撑爆堆
#    （2026-10-16 生产 OOM 事故：1756 个会话 = 608MB，占堆 57%）。
# ② 更关键的是判据本身：/ 与 /mcp 是两条独立路径，实际出现过
#    「/ 正常但 /mcp 不可用」的故障，探 / 会持续误报 healthy。
# 用 JSON-RPC 的 tools/list（最轻：只列工具名、不读写数据、不走 UI 会话路径）。
# 注意：不能用 GET /mcp —— 那是 SSE 长连接端点，会挂住直到超时。
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD curl -fsS -m 4 -X POST http://127.0.0.1:8900/mcp \
        -H 'Content-Type: application/json' \
        -H 'Accept: application/json, text/event-stream' \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' >/dev/null || exit 1

CMD ["/app/chronomem.cli", "serve"]
