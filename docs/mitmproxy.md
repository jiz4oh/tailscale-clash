# 可选 mitmproxy 抓包

两种 Compose 配置都包含默认关闭的 `mitmproxy` profile，使用官方 `mitmproxy/mitmproxy:latest` 镜像运行 mitmweb，不需要自制 addon，也不修改 Clash 配置。数据路径为：

```text
客户端命中抓包规则 → HTTP 代理 :8080 → mitmweb → MITMPROXY_UPSTREAM → 目标站点
```

只有客户端明确选择此代理的请求会被抓取；其他请求继续使用客户端原有规则。服务不自动启动或重启，`restart` 为 `no`。

## 启动与访问

先按 README 启动 ShellCrash，确认所选上游可达、共享网络中 `8080` 和 `8081` 未被占用。在部署目录的 `.env` 中设置独立的强认证信息和上游地址：

```dotenv
MITMPROXY_AUTH='username:replace-with-a-strong-password'
MITMPROXY_UPSTREAM=http://shellcrash:7890
```

`MITMPROXY_UPSTREAM` 接受完整的 HTTP(S) 代理 URL，未设置或为空时默认使用 `http://shellcrash:7890`。`shellcrash` 是 Compose 服务名，由 Docker 内置 DNS 解析，无需填写容器 IP；基础配置使用 Compose 默认网络，旁路由配置使用 `proxy` macvlan 网络。使用其他 Clash 时直接改为其可达地址，例如 `http://192.0.2.10:7890`；该值不读取或跟随 ShellCrash 的现有设置，默认端口不可用时也需显式修改此变量。现有 ShellCrash 若监听 `37890`，设置 `MITMPROXY_UPSTREAM=http://shellcrash:37890`。ShellCrash 的代理入口需接受容器网络地址上的连接。

`MITMPROXY_AUTH` 的格式为 `username:password`。Compose 单引号保留 `$` 等字符的字面值；启动脚本从环境读取并作为一个参数传递，不把值拼进 shell 命令。空值不会阻止默认 Compose 配置渲染，但启动 mitmproxy 时会立即报错退出。Docker 环境和进程参数对具备相应管理权限的用户可见。

基础配置使用：

```sh
docker compose -f compose.yaml --profile mitmproxy up -d --no-deps mitmproxy
docker compose -f compose.yaml --profile mitmproxy logs mitmproxy
```

Linux 旁路由将命令中的 `compose.yaml` 替换为 `compose.router.yaml`。`--no-deps` 要求 ShellCrash 已运行，避免本次抓包操作更新依赖服务。

- HTTP 代理：`<TAILSCALE_IP>:8080`；旁路由的 LAN 客户端也可用 `<SHELLCRASH_IP>:8080`。
- Web UI：`http://<TAILSCALE_IP>:8081/`；旁路由也可用 `http://<SHELLCRASH_IP>:8081/`。
- 从日志中的 Web URL 复制 `?token=...`，保留 token 并将 `0.0.0.0` 换为上述可达地址。Web token 与代理认证独立，每次启动随机生成，不配置固定 Web 密码。

服务共享 ShellCrash 网络命名空间，不增加设备、网络权限或宿主端口映射。`web_host=0.0.0.0` 允许远程访问 Web UI，`block_global=false` 允许包括 Tailnet 地址在内的客户端来源；请用 Tailnet ACL 和 LAN 防火墙限制 `8080/8081`，不要将它们转发至公网。Web UI 使用 HTTP，LAN 访问应限于可信网络。

## CA 与客户端规则

1. 在客户端添加 HTTP 代理，服务器使用上述可达地址、端口 `8080`，用户名和密码对应 `MITMPROXY_AUTH`。不要将其配置为 SOCKS5 代理。
2. 临时让 `mitm.it` 走这个代理，访问 `http://mitm.it`，下载并安装当前实例的 CA。iOS 还需在系统证书信任设置中启用该 CA 的完全信任；Android 应用是否接受用户 CA 取决于其网络安全配置。
3. 在客户端将需要抓包的域名规则指向这个 HTTP 代理，并放在会提前匹配的规则之前；其余规则沿用原配置。不要在 ShellCrash 中将这些请求再指回 `8080`，否则会形成回环。
4. 打开 Web UI，访问目标 HTTPS 站点，确认能看到请求和响应正文。完成后撤销客户端规则并移除不再需要的 CA 信任。

CA 和私钥持久化在 `./mitmproxy/`，挂载到 `/home/mitmproxy/.mitmproxy`，目录已被 Git 忽略。只分发 `mitmproxy-ca-cert.pem` 等公开证书，不分发含私钥的 `mitmproxy-ca.pem`，也不要提交抓包正文或凭据。保留此目录可在重启后继续使用相同 CA。

证书固定、不接受用户 CA 的应用、绕过 HTTP 代理的连接及 UDP/QUIC 流量可能无法捕获或解密；客户端若支持，可针对测试目标禁用 QUIC 或选择 TCP。不要用关闭上游 TLS 验证来解决客户端证书信任问题。

## 最小验收

先使用 README 中的测试 auth key 和合成网络变量渲染配置。可用 `--env-file /dev/null` 排除本地 `.env`，并分别执行：

```sh
docker compose --env-file /dev/null -f compose.yaml config --quiet
docker compose --env-file /dev/null -f compose.yaml --profile mitmproxy config --quiet
docker compose --env-file /dev/null -f compose.yaml config --services
docker compose --env-file /dev/null -f compose.yaml --profile mitmproxy config --services
```

命令要求在环境中显式提供 README 的测试变量；旁路由使用 `compose.router.yaml`，并补全 README 的合成网络变量。默认服务列表不应包含 `mitmproxy`，profile 列表应包含它。渲染不要求 `MITMPROXY_AUTH` 非空，也不代表容器或网络已通过验收。

服务启动后，在可达的测试客户端检查 HTTP 代理认证和 CA：

```sh
# Missing authentication must return HTTP 407.
curl --noproxy '' -i --proxy http://<PROXY_IP>:8080 http://example.com/

# Set MITMPROXY_AUTH locally and copy only the public CA certificate to the client.
curl --noproxy '' --proxy http://<PROXY_IP>:8080 \
  --proxy-user "$MITMPROXY_AUTH" --cacert ./mitmproxy-ca-cert.pem \
  https://example.com/
```

第二个请求应成功，并在 Web UI 中显示解密后的 HTTPS 请求、响应；同时确认无 token 的 Web 访问需要认证。再经客户端域名规则重复请求，确认只有选中的流量进入抓包代理。默认不将流量写盘，需要保留证据时由操作者从 Web UI 导出并妥善保管。

## 停止

先撤销客户端抓包规则，再停止服务：

```sh
docker compose -f compose.yaml --profile mitmproxy stop mitmproxy
```

旁路由同样替换 Compose 文件名。停止命令保留 CA 目录；禁用 profile 不会自动停止已经运行的容器。ShellCrash 被重新创建后，应在准备抓包时重新创建 mitmproxy，使其共享新的网络命名空间。

## 上游参考

- [官方 Docker 镜像](https://hub.docker.com/r/mitmproxy/mitmproxy)
- [代理模式](https://docs.mitmproxy.org/stable/concepts/modes/)
- [选项与认证](https://docs.mitmproxy.org/stable/concepts/options/)
- [证书安装](https://docs.mitmproxy.org/stable/concepts/certificates/)
