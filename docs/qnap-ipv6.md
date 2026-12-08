# QNAP 双栈直连流程

本文记录在 QNAP 上运行本仓库 Linux 旁路由完整配置时，给 ShellCrash/Tailscale 共享网络命名空间增加公网 IPv6，使 Tailnet peer 可以通过 IPv6 直连。QNAP 是运行环境差异，不新增仓库配置；仓库仍只支持基础配置 `compose.yaml` 和 Linux 旁路由完整配置 `compose.router.yaml`。

## 适用边界

- QNAP 需要 macvlan、LAN 旁路由或宿主与容器互访时，按 Linux 旁路由配置运行。
- 仅需要 Tailnet fake-IP 入站时，使用基础配置，不需要物理网卡、macvlan 或 host shim。
- Tailscale 自动分配的 `fd7a:115c:a1e0::/48` 是 Tailnet 地址；公网 IPv6 必须配置在 ShellCrash macvlan 的 `eth0` 上，不能手工添加到 `tailscale0`。
- `tailscale` 使用 `network_mode: service:shellcrash`，因此 sidecar 会共享 ShellCrash 的公网 IPv6、默认路由和 UDP 监听能力。

## 部署变量

QNAP 的 `/share/Config/shellcrash/.env` 负责保存实际网络参数。真实前缀、地址和端口只放在 QNAP，不提交到仓库。

| 变量 | 作用 |
| --- | --- |
| `IPV6_SUBNET` | 上游路由器提供给该 LAN 的可路由 IPv6 `/64` |
| `IPV6_GATEWAY` | `IPV6_SUBNET` 中真实可达的 IPv6 网关 |
| `SHELLCRASH_IPV6` | 分配给 ShellCrash macvlan 的未占用全局 IPv6 |
| `TS_TAILSCALED_EXTRA_ARGS` | 传给 `tailscaled`；固定公网 UDP 入站时可设置 `--port=<UDP_PORT>` |

QNAP 的完整 Compose 文件还必须把 ShellCrash 服务连接到预先创建的双栈外部 macvlan，并声明静态 IPv6。下面只表达所需网络语义，实际服务和其他配置以 QNAP 当前完整 Compose 文件为准：

```yaml
services:
  shellcrash:
    networks:
      proxy:
        ipv4_address: ${SHELLCRASH_IP:?set SHELLCRASH_IP in .env}
        ipv6_address: ${SHELLCRASH_IPV6:?set SHELLCRASH_IPV6 in .env}

networks:
  proxy:
    external: true
    name: ${MACVLAN_NETWORK_NAME:?set MACVLAN_NETWORK_NAME in .env}
```

`tailscale` 不需要单独声明 IPv6 地址；它通过共享 ShellCrash 的网络命名空间获得同一地址。

## 执行步骤

### 1. 读取上游 IPv6 信息

在 QNAP 上确认 parent interface 的全局地址、默认路由和网关邻居：

```sh
ip -6 addr show dev <PARENT_IFACE>
ip -6 route show
ip -6 route get 2606:4700:4700::1111
ip -6 neigh show dev <PARENT_IFACE>
```

从这里取得 `IPV6_SUBNET` 和 `IPV6_GATEWAY`。选择 `SHELLCRASH_IPV6` 前确认该地址未被其他设备使用，并确认上游路由器允许该 `/64` 的 LAN 转发。

### 2. 渲染并检查 QNAP Compose

QNAP 部署目录固定为 `/share/Config/shellcrash`，使用其中已经合并好的完整 `compose.yaml`；仓库的逻辑来源是 `compose.router.yaml`。QNAP 部署不再叠加第二份 Compose 文件：

```sh
DEPLOY_DIR=/share/Config/shellcrash
DOCKER=/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker
COMPOSE_FILE="$DEPLOY_DIR/compose.yaml" # QNAP 上合并后的完整 Compose 文件

"$DOCKER" compose --env-file "$DEPLOY_DIR/.env" \
  -f "$COMPOSE_FILE" config --quiet
```

确认渲染结果同时包含 `SHELLCRASH_IP`、`SHELLCRASH_IPV6`，并且 `tailscale` 仍使用 `network_mode: service:shellcrash`。不需要读取或打印 `TS_AUTHKEY`。

### 3. 创建双栈外部 macvlan

QNAP Container Station 可能自动拉起仍标记为运行中的项目。先在 Container Station 停止该项目，再执行网络替换。删除旧网络前，确认它只连接目标 ShellCrash 服务及其共享命名空间；如果还连接其他容器，先停止并处理这些依赖，不要直接删除网络。

```sh
DEPLOY_DIR=/share/Config/shellcrash
DOCKER=/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker

# 从 .env 和 `docker network ls` 填入以下值，不要使用仓库默认值。
NETWORK_NAME="<MACVLAN_NETWORK_NAME>"
PARENT_IFACE="<PARENT_IFACE>"
LAN_SUBNET="<LAN_SUBNET>"
GATEWAY_IP="<GATEWAY_IP>"
MACVLAN_IP_RANGE="<MACVLAN_IP_RANGE>"
IPV6_SUBNET="<IPV6_SUBNET>"
IPV6_GATEWAY="<IPV6_GATEWAY>"
SHELLCRASH_CONTAINER=shellcrash
TAILSCALE_CONTAINER=shellcrash-tailscale

"$DOCKER" network inspect "$NETWORK_NAME" --format '{{json .Containers}}'
```

人工确认上一步只有目标 endpoint 后，再执行以下替换：

```sh
"$DOCKER" stop "$SHELLCRASH_CONTAINER" "$TAILSCALE_CONTAINER"
"$DOCKER" network disconnect -f "$NETWORK_NAME" "$SHELLCRASH_CONTAINER" 2>/dev/null || true
"$DOCKER" network rm "$NETWORK_NAME"
"$DOCKER" network create \
  --driver macvlan \
  --ipv6 \
  --subnet "$LAN_SUBNET" \
  --gateway "$GATEWAY_IP" \
  --ip-range "$MACVLAN_IP_RANGE" \
  --subnet "$IPV6_SUBNET" \
  --gateway "$IPV6_GATEWAY" \
  --opt parent="$PARENT_IFACE" \
  "$NETWORK_NAME"
```

`--ipv6` 和第二组 `--subnet`/`--gateway` 是关键；只在 Compose 服务中写 `ipv6_address`，不会为已经存在的 external network 打开 IPv6。

### 4. 重建目标服务

```sh
"$DOCKER" compose --env-file "$DEPLOY_DIR/.env" \
  -f "$COMPOSE_FILE" \
  up -d --force-recreate shellcrash tailscale
```

`host-shim` 使用 host network，与 macvlan 的公网 IPv6 地址无关。需要宿主访问 `SHELLCRASH_IP` 时，保留 host shim；需要容器访问宿主服务时，使用 `HOST_SHIM_IP`，不要使用宿主 parent interface 的原始地址。

## 验证

先验证 Docker 网络和共享命名空间：

```sh
"$DOCKER" network inspect "$NETWORK_NAME" \
  --format 'ipv6={{.EnableIPv6}} ipam={{json .IPAM.Config}}'
"$DOCKER" inspect "$SHELLCRASH_CONTAINER" \
  --format '{{json .NetworkSettings.Networks}}'
"$DOCKER" exec "$SHELLCRASH_CONTAINER" ip -6 addr show dev eth0
"$DOCKER" exec "$SHELLCRASH_CONTAINER" ip -6 route show
"$DOCKER" exec "$SHELLCRASH_CONTAINER" ip -6 route get 2606:4700:4700::1111
"$DOCKER" exec "$SHELLCRASH_CONTAINER" ping6 -c 3 -W 2 2606:4700:4700::1111
```

预期结果：

- Docker 网络显示 `EnableIPv6=true`，IPAM 同时包含 IPv4 和 IPv6 `/64`。
- `eth0` 有 `SHELLCRASH_IPV6/64`，并存在经 `IPV6_GATEWAY` 的默认 IPv6 路由。
- 容器可以访问公网 IPv6。

再检查 Tailscale：

```sh
"$DOCKER" exec "$TAILSCALE_CONTAINER" tailscale ip -6
"$DOCKER" exec "$TAILSCALE_CONTAINER" tailscale status
"$DOCKER" exec "$TAILSCALE_CONTAINER" tailscale netcheck
```

`tailscale ip -6` 显示 `fd7a:...` 是正常的，它不是公网地址。最终结果要从一台同时具备公网 IPv6 的其他 Tailnet 节点验证：

```sh
tailscale ping --verbose --until-direct=true --c=3 <TS_HOSTNAME>
```

成功结果应包含：

```text
via [<SHELLCRASH_IPV6>]:<UDP_PORT>
```

同时验证 QNAP 宿主与容器的互访路径：

```sh
# QNAP 宿主经 host shim 访问 ShellCrash
ip route get <SHELLCRASH_IP>
curl -x http://<SHELLCRASH_IP>:37890 -o /dev/null \
  -w '%{http_code}\n' https://www.gstatic.com/generate_204

# 容器经 HOST_SHIM_IP 访问 QNAP 宿主服务
"$DOCKER" exec "$SHELLCRASH_CONTAINER" \
  nc -z -w 3 <HOST_SHIM_IP> <HOST_PORT>
```

如果 QNAP 使用固定公网 UDP 端口，确认 `TS_TAILSCALED_EXTRA_ARGS` 中的端口、上游网关转发端口和外部 peer 看到的端口保持一致。没有公网 IPv6 的 peer 仍可能通过 IPv4 或 DERP 连接，这不影响 IPv6 直连验证。

## 故障定位

- 容器只有 `fd7a:...`，没有全局 IPv6：检查 external macvlan 是否以双栈 IPAM 创建，Compose 是否给 `shellcrash` 声明了 `ipv6_address`，以及容器是否有默认路由。
- 容器显示 `Network unreachable`：检查 `EnableIPv6`、`IPV6_SUBNET`、`IPV6_GATEWAY` 与上游 `/64` 是否一致。
- 容器能访问公网 IPv6，但 peer 没有 `via [IPv6]:UDP_PORT`：检查 peer 自身的公网 IPv6、QNAP/上游 IPv6 防火墙，以及 `tailscaled` 监听和端口转发。
- `netcheck` 的 `GlobalV6` 为空，但实际 peer 显示 `via [IPv6]:port`：IPv6 直连已经成立。自定义 DERP map 缺少 IPv6 STUN endpoint 只会影响探测结果，不能单独推翻实际 endpoint。
- 宿主访问 `SHELLCRASH_IP` 失败：检查 host shim 是否显示 `macvlan mode bridge`，并确认存在精确的 `SHELLCRASH_IP/32` 路由。
- 容器访问宿主服务失败：检查宿主服务是否监听对应端口，以及容器是否使用 `HOST_SHIM_IP`。
- 上游 IPv6 前缀变化：在 QNAP `.env` 同步更新 `IPV6_SUBNET`、`IPV6_GATEWAY`、`SHELLCRASH_IPV6`，重建双栈 macvlan 和 ShellCrash；不要把旧前缀写入仓库。

双栈切换或回滚只操作 QNAP 的部署目录、`.env` 和外部网络。备份放在 QNAP 管理目录或临时目录，不提交到 Git；回滚 IPv4-only 时，以原 IPv4 IPAM 重建同名 macvlan，再执行 `up -d --force-recreate`。
