# mihomo 内置 Tailscale 能力调查

调查日期：2026-08-24

调查对象：mihomo `Meta` 分支提交 `ac017cdd246ce8bd547653d927e7bf77d7ee73d5`，以及本项目当前的 ShellCrash + Tailscale Compose 流量路径。

mihomo 的 `go.mod` 声明依赖 `github.com/metacubex/tailscale v0.0.0-20260807072706-a4fb5feabcbb`；下文底层 `tsnet` API 的源码链接固定到可复核的 MetaCubeX/tailscale `ff0ecd81818198276db45f60d6912b4ef518fac4` 提交。wrapper 本身的能力判断直接来自 mihomo 提交，不依赖对底层未公开配置的推测。

## 结论

当前 mihomo 内置的 `type: tailscale` 不能完全替代本项目的 Tailscale sidecar。

- mihomo 的集成是一个进程内的 Tailscale 出站代理：负责从 mihomo 发起 TCP/UDP 连接、使用 Tailscale DNS，并可接受其他节点发布的路由或选择其他 exit node。
- 底层 `tsnet` 库本身提供 `Server.Listen`、`ListenPacket` 和 TCP/UDP fallback handler，因此具备应用级入站 API；mihomo 当前 wrapper 没有调用这些 API，也没有把入站连接接到 HTTP/SOCKS/TUN/透明代理入口。
- 当前 wrapper 没有发布 `advertise-routes`、`advertise-exit-node` 或 `snat-subnet-routes` 的配置/实现。它不能承担本项目依赖的 `28.0.0.0/8` fake-IP 子网路由通告，也不能直接成为当前旁路由模式的 exit node。
- 因而，当前 Tailnet-only 的“Tailnet 客户端访问 fake-IP 并进入 ShellCrash 透明代理”以及旁路由的“LAN 转发 + exit node”都不能通过配置一个 mihomo Tailscale 出站来替代。

## 当前项目实际依赖的能力

公共 Compose 启动一个 `tailscale/tailscale` sidecar，并让它与 ShellCrash 共享网络命名空间；sidecar 使用内核 TUN、`NET_ADMIN` 和 `TS_ROUTES`，把 `28.0.0.0/8` 作为可达路由通告出去。见 [`compose.yaml`](../compose.yaml#L17-L35)。

旁路由完整配置加入 `--advertise-exit-node --snat-subnet-routes=true`，并启用 IPv4/IPv6 forwarding。见 [`compose.router.yaml`](../compose.router.yaml#L1-L23)。

Tailnet-only 的实际路径是：

```text
Tailnet client
  -> advertised route 28.0.0.0/8
  -> kernel tailscale0 in the shared namespace
  -> ShellCrash firewall / fake-IP DNS
  -> CrashCore / mihomo TUN
  -> proxy group or DIRECT
```

项目文档同时要求把 `100.64.0.0/10` 加入 ShellCrash 的透明路由网段，使来自 Tailnet 的流量进入透明代理。见 [`docs/architecture.md`](architecture.md#L40-L58) 和 [`docs/shellcrash-tui.md`](shellcrash-tui.md#L28-L36)。

## mihomo wrapper 的源码证据

### 它被建模为 outbound proxy

配置示例把 `type: tailscale` 放在代理列表中，并将其描述为“出站代理”。暴露的 Tailscale 选项只有身份、状态目录、UDP、`accept-routes`、`exit-node` 等客户端/出站选项，没有 `advertise-routes` 或监听器选项。见 [mihomo `docs/config.yaml`](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/docs/config.yaml#L1345-L1363) 和 [解析器](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/adapter/parser.go#L205-L211)。

### TCP 只走 Tailscale 出站拨号

`DialContext` 获取 tsnet 的 userspace netstack，然后调用 `DialContextTCPWithBind` 建立到目标的 TCP 连接，最后把连接包装成 mihomo outbound adapter。源码：[mihomo `adapter/outbound/tailscale.go`](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/adapter/outbound/tailscale.go#L349-L384)。

该文件没有调用 `tsnet.Server.Listen`，也没有调用 `RegisterFallbackTCPHandler`。因此 Tailnet 入站 TCP 不会被分派给 mihomo 的普通 listener 或透明代理。

### UDP 的 `ListenPacket` 是临时出站 socket

`ListenPacketContext` 先解析目标地址，使用本节点的 Tailscale IP，并调用 `t.server.ListenPacket("udp", <本节点 IP>:0)`。它返回的是当前 outbound UDP 会话使用的 packet connection，不是固定端口的 mihomo 入站服务，也没有接入用户流量的 handler。源码：[mihomo `adapter/outbound/tailscale.go`](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/adapter/outbound/tailscale.go#L386-L417)。

### prefs 只覆盖接受路由和使用 exit node

`buildTailscaleMaskedPrefs` 只处理：

- `AcceptRoutes` -> `RouteAll`；
- `ExitNode`；
- `ExitNodeAllowLANAccess`。

没有设置或发布 `AdvertiseRoutes`，也没有设置 `AdvertiseExitNode`。源码：[mihomo `adapter/outbound/tailscale.go`](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/adapter/outbound/tailscale.go#L314-L347)。

### 构建条件

真实 Tailscale 实现要求 `with_gvisor` 且不能带 `no_tailscale`；否则 stub 会直接返回“tailscale support is disabled”。mihomo 的 Makefile 默认构建使用 `-tags with_gvisor`。见 [stub](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/adapter/outbound/tailscale_stub.go#L1-L27) 和 [Makefile](https://github.com/MetaCubeX/mihomo/blob/ac017cdd246ce8bd547653d927e7bf77d7ee73d5/Makefile#L14-L17)。

即便构建标签满足，能力仍然是上述 outbound-only wrapper；构建标签不会自动增加入站或路由通告能力。

## 底层 tsnet 的能力边界

底层 `tsnet` 是进程内 userspace Tailscale 节点。其包说明明确区分 `Server.Listen`/`Server.Dial`，并说明它使用 userspace TCP/IP stack，不需要系统级网络配置。见 [tsnet 包说明](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/tsnet/tsnet.go#L4-L27)。

它确实有应用级入站 API：

- `Server.Listen` 注册只在 Tailnet 上监听的 TCP listener；
- `Server.ListenPacket` 注册 UDP listener；
- `RegisterFallbackTCPHandler` 和 `RegisterFallbackUDPHandler` 接管没有 listener 命中的流。

见 [Listen/ListenPacket](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/tsnet/tsnet.go#L1356-L1445) 和 [fallback handlers](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/tsnet/tsnet.go#L364-L384)。

但这不等于“mihomo 已经支持 Tailnet 入站转发”：

1. tsnet 的入站 API 需要应用显式注册 listener 或 fallback handler；mihomo wrapper 没有注册。
2. 当前 tsnet flow handler 在没有匹配 listener/fallback 时返回 `nil, true`，netstack 将 TCP 流拒绝；UDP 同样在 handler 返回空值时关闭。见 [tsnet flow dispatch](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/tsnet/tsnet.go#L1320-L1342) 和 [netstack TCP/UDP dispatch](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/wgengine/netstack/netstack.go#L1698-L1712)。
3. netstack 源码中存在将某些 flow 转发到本地 backend 或其他地址的内部机制，但它需要进入对应的 netstack handler 路径；它不是 mihomo 当前对外暴露的通用 L3 router，也没有把任意 Tailnet IP 包注入 mihomo 的透明代理 TUN。见 [TCP forwarding](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/wgengine/netstack/netstack.go#L1754-L1807) 和 [UDP forwarding](https://github.com/MetaCubeX/tailscale/blob/ff0ecd81818198276db45f60d6912b4ef518fac4/wgengine/netstack/netstack.go#L2074-L2129)。

## 能力矩阵

| 能力 | 当前 sidecar + ShellCrash | mihomo `type: tailscale` | 结论 |
| --- | --- | --- | --- |
| 加入 Tailnet | 支持 | 支持（需要 `with_gvisor`） | 两者都有 |
| mihomo 发起 TCP/UDP Tailscale 出站 | 间接支持 | 直接支持 | 内置实现可承担这一项 |
| mihomo 使用 Tailscale DNS | 由 Tailnet/ShellCrash 路径提供 | 支持进程内 Tailscale DNS 查询 | 仅属于本地解析能力 |
| Tailnet 客户端访问固定 TCP/UDP 入站端口 | 共享命名空间中的内核接口可达 | 当前 wrapper 不支持 | 需要外部 sidecar 或改 mihomo |
| `28.0.0.0/8` fake-IP 子网路由通告 | `TS_ROUTES` 支持 | 无对应选项/代码 | 不能替代 |
| exit-node 通告 | 旁路由完整配置支持 | 只有选择其他 exit node | 不能替代 |
| 任意 Tailnet IP 流量进入透明代理/TUN | 内核 TUN + forwarding + ShellCrash 防火墙 | 无通用 L3 ingress/forwarding 接口 | 不能替代 |
| QNAP iptables-legacy / Linux forwarding 路径 | 直接使用 | userspace tsnet 不接入该内核路径 | 不能替代 |

## 迁移判断

### 可以做的缩减

如果目标只是让 mihomo 的某些出站请求经由 Tailnet 访问其他节点，或让 mihomo 作为 Tailnet client 使用另一个 exit node，当前内置实现可以替代“为这些出站请求单独维护 tailscaled”的需求。

### 当前需求不能直接迁移

本项目的核心用户可见行为是 fake-IP + 透明代理：客户端把 `28.x` 目标包发给被通告的子网路由，流量再进入 ShellCrash 的 TUN/防火墙。当前 mihomo 内置 Tailscale 没有发布这条子网路由，也没有接收任意 Tailnet IP 包并交给透明代理的入口，所以不能保留该行为。

### 若要单进程化，需要的工作

至少需要在 mihomo 中新增独立的 Tailscale inbound 集成：

1. 用 `tsnet.Server.Listen`/`ListenPacket` 或 fallback handler 把 Tailnet L4 流接到 mihomo 的 HTTP/SOCKS/TProxy 入口；
2. 若要保留 fake-IP 透明代理，还需要把 tsnet 的 packet/TUN 路径与 mihomo 的 TUN/路由处理打通，而非只转发 TCP/UDP socket；
3. 增加 `advertise-routes`、exit-node 通告、ACL/批准和转发/NAT 的完整生命周期；
4. 在基础 Docker 配置和 Linux 旁路由配置上分别验证 TCP、UDP、DNS、`28.0.0.0/8`、重启恢复和路由撤销。

这已经是 mihomo 网络栈功能开发，不是把现有 ShellCrash 配置改成一个 `type: tailscale` 节点。

## 推荐

保留当前 Tailscale sidecar 作为 Tailnet ingress、子网路由通告和 L3 forwarding 层；如果需要使用 mihomo 内置 Tailscale，可把它作为额外的 outbound 能力引入。仓库当前由 `compose.yaml` 提供基础配置，并由完整的 `compose.router.yaml` 提供 Linux 旁路由；本调研不改变这条部署边界。
