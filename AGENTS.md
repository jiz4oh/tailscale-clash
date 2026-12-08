# Agent 工作说明

## 项目定位

- Tailscale + ShellCrash Docker 透明代理栈，使用官方 `juewuy/shellcrash` 镜像。
- `tailscale` 通过 `network_mode: service:shellcrash` 共享网络命名空间；订阅、节点、规则和端口由 ShellCrash TUI 管理。

## 支持配置

- 基础配置：只加载 `compose.yaml`，普通 Docker bridge，提供 Tailnet fake-IP 入站。
- Linux 旁路由：只加载完整的 `compose.router.yaml`，使用 macvlan、host shim、IPv4/IPv6 forwarding，并通告 exit-node。
- QNAP 旁路由：只加载完整的 `compose.qnap.yaml`，配合 `container/shellcrash/Dockerfile.qnap`（`iptables-legacy`）与 `container/shellcrash/qnap-host-shim.sh`（按桥接隔离 `bridge-nf-call-iptables`），挂载双外部网络（双栈 `proxy` + `backend`）。
- 仓库不写入个人网络默认值、命名 volumes 或凭据。

## 不变量

- fake-IP range 固定为 `28.0.0.0/8`，`TS_ROUTES` 必须与其一致。
- Tailnet 流量源地址是 `100.64.0.0/10`，必须加入 TUI 流量过滤的自定义透明路由网段。
- `TS_TAILSCALED_EXTRA_ARGS` 是可选的 `tailscaled` 参数；需要固定公网 UDP 入站时由部署环境设置 `--port=<UDP_PORT>`，并在上游网关配置同端口转发与端口保持。仓库不写入个人端口默认值。
- Tailscale 的 `fd7a:115c:a1e0::/48` 是自动分配的 Tailnet 地址；公网 IPv6 直连地址必须配置在共享命名空间的 ShellCrash macvlan 上，不能手工添加到 `tailscale0`。
- QNAP 旁路由部署目录为 `/share/Config/shellcrash`；`IPV6_SUBNET`、`IPV6_GATEWAY`、`SHELLCRASH_IPV6` 只属于部署环境，外部 macvlan 网络必须先以双栈 IPAM 创建，再在 ShellCrash 服务中设置 `ipv6_address`。完整执行和验证流程见 `docs/qnap-ipv6.md`。
- TUI 使用 `Mix` 或 `Tun`、DNS `mix`。
- 整个 `./shellcrash/` 挂载到 `/etc/ShellCrash`，不逐项声明 ShellCrash 目录。
- Linux router 的 `host-shim` 使用 host network、`NET_ADMIN` 和官方 `tailscale/tailscale` 镜像，创建 `macvlan mode bridge`，为 `SHELLCRASH_IP/32` 加精确路由。
- 不提交 `.env`、`tailscale-state/` 或任何 auth key；提交信息使用 Conventional Commits。

## 常用命令

- 基础配置：`docker compose -f compose.yaml up -d`
- Linux 旁路由：`docker compose -f compose.router.yaml up -d`
- QNAP 旁路由：`./scripts/deploy.sh --mode qnap --dir <DEPLOY_DIR> --docker <DOCKER_BIN> [--dry-run]`
- 漂移检查：`./scripts/check-drift.sh --mode qnap --dir <DEPLOY_DIR>`
- 进入 TUI：`docker exec -it shellcrash sh -l`
- Tailscale 状态：`docker exec shellcrash-tailscale tailscale status --json`
- 公网 UDP endpoint：`docker exec shellcrash-tailscale tailscale netcheck`
- IPv6 路由：`docker exec shellcrash ip -6 route get 2606:4700:4700::1111`
- 路由检查：`docker exec shellcrash-tailscale tailscale debug prefs | grep -A4 '"AdvertiseRoutes"'`
- Tailnet DNS：`docker exec shellcrash-tailscale tailscale ip -4`
- 代理验证：基础配置使用 `<TAILSCALE_IP>`；旁路由使用 `<SHELLCRASH_IP>`，端口为 `37890`。

## 修改与验证

- Compose 变更后，用测试 auth key 和文档中的显式测试网络值，对 `compose.yaml`、`compose.router.yaml` 和 `compose.qnap.yaml` 分别执行 `docker compose ... config --quiet`。
- router 变更后检查完整配置包含 `proxy` macvlan 和 `host-shim`，并验证宿主到 `SHELLCRASH_IP`、容器到 `HOST_SHIM_IP` 的双向访问。
- 生产文件修改前先备份；重启后检查容器状态、Tailscale 通告、fake-IP DNS 和 Tailnet 客户端直连出站。
- 配置固定公网 UDP 入站时，确认 `netcheck` 端口稳定，并从另一台 Tailnet 节点执行冷启动直连测试。
- QNAP IPv6 验证必须同时检查 Docker 网络 `EnableIPv6`、ShellCrash 全局 IPv6/默认路由，以及另一台具备公网 IPv6 的 Tailnet 节点是否显示 `[SHELLCRASH_IPV6]:UDP_PORT` endpoint；`netcheck GlobalV6` 受 DERP/STUN 探测点影响，不能单独作为判定条件。
- 平台差异通过 Docker runtime 能力判断：基础配置要求 Linux TUN/网络权限；旁路由要求原生 Linux rootful Docker、真实 parent interface 和 macvlan。
- 部署目录、生产 `.env` 和凭据由部署者本地环境提供，仓库不绑定个人路径或网络。
