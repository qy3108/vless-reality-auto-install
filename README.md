# VLESS + Vision + REALITY 自动安装

面向 Debian / Ubuntu VPS 的 Xray 自动部署脚本，提供 VLESS + REALITY + XTLS Vision，使用 TCP 443 对外提供服务，并由本机 Nginx 处理 REALITY 回落请求。

本项目的设计目标是保持传输路径简洁：不叠加额外代理层、不主动填充流量、不做随机分片，也不擅自修改系统 TCP 拥塞控制参数。优先考虑连接稳定性、延迟和实际吞吐，同时避免把“伪装参数越多越好”当作设计原则。

> **重要：没有任何配置可以保证流量不可识别或 VPS IP 永不被封锁。** REALITY 只能提供特定的握手与回落机制，实际可用性仍受 IP/ASN 声誉、机房线路、目标域名、网络环境、流量行为和客户端实现影响。请不要将本项目理解为“免封”或“不可检测”方案。

## 设计概览

- 协议：VLESS + REALITY + `xtls-rprx-vision`。
- 传输：TCP / RAW，公网服务端口 TCP 443。
- 域名：每台 VPS 使用独立子域名作为连接地址和 REALITY SNI。
- DNS：Cloudflare DNS only（灰云），A / AAAA 记录指向对应 VPS 公网地址。
- 回落：Nginx TLS 回落仅监听 `127.0.0.1:8443`，不向公网开放 8443。
- 证书：通过 acme.sh 和 Let's Encrypt HTTP-01 申请 ECDSA P-384 证书；不需要 Cloudflare API Token。
- 网络影响：不修改 SSH 配置、不清空系统防火墙规则、不修改 UDP 443 或其他 HY2 UDP 端口。
- 性能取舍：不自动启用 BBR，不修改系统默认 TCP congestion control 或 qdisc。

## 工作流程

```text
客户端
  │ VLESS + REALITY + Vision
  │ TCP 443
  ▼
VPS 公网地址
  ▼
Xray REALITY 入站
  ├─ REALITY 验证成功 → Vision → Xray 出站
  └─ 未通过验证       → 127.0.0.1:8443 Nginx TLS 回落
```

REALITY 回落网页只是本机 Nginx 返回的站点内容，不是独立的抗封锁机制，也不能保证主动探测无法识别。

## 功能

### 系统与网络

- 支持 Debian / Ubuntu、systemd、amd64 / arm64。
- 自动检测公网 IPv4 / IPv6，可选择 IPv4、IPv6 或双栈监听。
- 双栈模式下可选择 Xray 出站固定使用 IPv4 或 IPv6。
- 交互确认当前 SSH TCP 端口；仅在项目专属防火墙链中放行，不修改 sshd。
- 检查域名 DNS 解析结果与 VPS 公网地址是否匹配。
- 检查 UFW / firewalld 等防火墙管理冲突；遇到不支持的现有防火墙环境时停止，而不是强行覆盖。

### Xray 与客户端

- 通过 XTLS 官方 Xray-install 安装 Xray-core；最低版本门槛为 `26.9.9`，安装器安装其当前提供的版本。
- 自动生成 REALITY X25519 密钥、Short ID 和 VLESS UUID。
- 支持生成 1–100 个客户端账号、标准 `vless://` 分享链接和 PNG 二维码。
- 使用 `xtls-rprx-vision`、TCP / RAW 传输和 Chrome TLS fingerprint。
- 新建受管 REALITY 入站显式设置 `minClientVer: "1.8.2"`，以兼容当前 Mihomo REALITY 实现所上报的客户端版本号。该设置是兼容性折中，不是抗审查强化参数。
- 分享链接包含 `support-x25519mlkem768=true`，供支持该 URI 扩展的 Mihomo 版本导入时使用。该参数只是客户端配置提示；实际 TLS 栈仍必须能在 ClientHello 中按要求发送 X25519MLKEM768 key share。

**客户端兼容性是部署前必须验证的事项。** Xray-core v26.9.8 起的 REALITY 握手要求 X25519MLKEM768 key share；仅设置 `minClientVer` 无法代替该密钥交换。反过来，仅设置 `support-x25519mlkem768` 也不能解决客户端版本号低于服务端门槛的问题。

Mihomo 的 REALITY 客户端版本目前为 `1.8.2`，而 Xray-core v26.7.11+ 在未显式设置时会采用更高的默认客户端版本门槛。官方 Mihomo 文档还明确说明不承诺兼容 Xray v26.7.11+。本项目显式设置 `minClientVer: "1.8.2"`，并在分享 URI 中加入 ML-KEM 提示，是为了让支持相应 uTLS 能力的 Mihomo 构建有机会完成握手；这不构成所有 Mihomo 版本都能连接的保证。请先在实际使用的 Mihomo 版本上测试连接并检查日志。

- [Mihomo REALITY 配置说明](https://wiki.metacubex.one/config/proxies/tls/#reality-opts)
- [Mihomo 关于 Xray 版本兼容性的说明](https://github.com/MetaCubeX/mihomo/issues/3193)

如果必须使用 Mihomo，请先在测试 VPS 上验证实际握手；若当前 Mihomo 构建无法与新版 Xray REALITY 建立连接，不要通过随意降低版本门槛或堆叠伪装参数来掩盖问题。应先选择明确支持该握手行为的客户端/服务端组合，再投入正式使用。

### Nginx 与证书

- 安装 Nginx，并配置 HTTP-01 Webroot。
- 直接下载 acmesh-official/acme.sh 的官方主程序，优先使用 `raw.githubusercontent.com`，失败时尝试 jsDelivr 镜像。
- 下载后检查文件大小、官方脚本 shebang、版本字段，并执行 `sh -n` 语法检查；不把未经校验的下载内容通过 shell 管道执行。
- 本项目只使用 HTTP-01 Webroot，因此只安装 acme.sh 核心脚本，并创建空的可选插件目录；不包含 DNS API、部署钩子和通知插件。
- 安装到 `/root/.acme.sh/`，保留 acme.sh 自带的每日证书续期 cron；不依赖 GitHub 压缩包下载和 `get.acme.sh` 的二次下载流程。
- 使用 acme.sh 和 Let's Encrypt HTTP-01 申请 ECDSA P-384 证书。
- 配置本机 `127.0.0.1:8443` TLS 回落与静态网页。
- 公网 TCP 80 用于 HTTP-01 证书签发和续期；公网 TCP 443 由 Xray 使用。
- 回落网页仅用于本地 TLS 回落响应，不应视为隐藏 IP 或防止封锁的保证。

### 防火墙与系统影响

- 使用项目专属 iptables / ip6tables 链管理所需放行规则。
- 放行安装时确认的 SSH TCP 端口、TCP 80 和 TCP 443。
- 不修改 INPUT 默认策略，不清空其他防火墙链，不主动关闭其他服务端口。
- 不添加、不删除、不限制 UDP 443 规则；HY2 等 UDP 服务不由本项目管理。
- 不修改云厂商安全组。云安全组仍需自行放行所需 TCP 端口。
- 不修改 SSH 端口或 sshd 配置。
- 不自动启用 BBR，不写入 sysctl 配置，不修改系统 TCP congestion control 或 qdisc。

### Xray 路由与出站

- 针对本项目管理的 VLESS 入站，添加 `geosite:cn` 和 `geoip:cn` 拦截规则。
- 其余本项目 VLESS 流量通过专属 freedom 出站，并按安装时选择的地址族固定使用 IPv4 或 IPv6。
- 脚本会尝试保留原有 Xray 配置中的其他入站、出站和路由规则；同一 Xray 进程中的其他业务仍可能受到 Xray 更新或重启影响。

### 自动更新与备份

- 安装每周日 04:20 运行的 Xray 更新 timer，并加入最多 30 分钟随机延迟。
- 更新 Xray-core 和 Geo 数据前创建备份。
- 更新后检查 Xray 版本、Geo 数据文件和配置；失败时尝试恢复旧 Xray 二进制与数据。
- 更新会重启 Xray 服务；同一 Xray 进程承载的其他入站或协议也可能短暂中断。
- 备份位于 `/root/vless-reality/backups/`。请预留磁盘空间并定期检查备份占用。

## 环境要求

- Debian 或 Ubuntu，使用 systemd。
- amd64 或 arm64。
- root 权限。
- VPS 至少有一种可用公网地址：IPv4 或 IPv6。
- 已在 Cloudflare DNS 创建本机子域名，记录设为 DNS only（灰云）。
- 云厂商安全组 / 云防火墙按实际监听地址族放行：
  - SSH TCP 端口（安装时确认）
  - TCP 80（Let's Encrypt HTTP-01）
  - TCP 443（VLESS + REALITY）

## 安装

以 root 身份执行：

```bash
apt-get update
apt-get install -y curl ca-certificates
bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh")
```

也可以先下载，再执行：

```bash
curl -fL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" \
  -o /root/vless-reality-auto-install.sh

bash /root/vless-reality-auto-install.sh
```

安装过程会交互确认地址族、VPS 公网地址、SSH TCP 端口、Cloudflare 子域名、证书通知邮箱、双栈出站地址族以及客户端账号数量和备注前缀。

## 安装后主要文件

| 内容 | 路径 / 名称 |
|---|---|
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| 私钥、UUID、Short ID 状态 | `/root/vless-reality/state.json` |
| 分享链接和二维码 | `/root/vless-reality/share/` |
| 备份目录 | `/root/vless-reality/backups/` |
| 防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙服务 | `vless-reality-firewall.service` |
| 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| 更新服务 | `vless-reality-xray-update.service` |
| 更新定时器 | `vless-reality-xray-update.timer` |
| Nginx 网站目录 | `/var/www/vless-reality/` |
| Nginx 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| ACME 证书目录 | `/root/.acme.sh/` |

`state.json`、Xray 配置、REALITY 私钥、客户端 UUID、分享链接和二维码均属于敏感信息。不要将它们上传到公开仓库或发送给不可信的人。

## 常用检查命令

```bash
# Xray 服务状态
systemctl status xray --no-pager

# Xray 日志
journalctl -u xray -n 100 --no-pager

# 检查 Xray 配置
/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json

# 查看 TCP 443 监听
ss -lntp | grep ':443'

# 检查 Nginx 配置
nginx -t
systemctl status nginx --no-pager

# 查看自动更新定时器
systemctl list-timers vless-reality-xray-update.timer

# 查看项目防火墙链
iptables -S vless-reality-managed-v2-v4
ip6tables -S vless-reality-managed-v2-v6
```

## 性能、隐蔽性与可用性原则

- 不额外叠加代理中转、随机填充、流量膨胀或包分片，避免引入额外延迟、CPU 消耗和带宽开销。
- 不因“伪装”目的频繁更换 SNI、随意轮换 TLS fingerprint 或堆叠多层传输协议。
- 不自动修改 BBR、qdisc 或其他系统级网络参数；如需调整，应单独测试并评估对 VPS 其他 TCP 服务的影响。
- REALITY 不会自动提高线路速度。实际体验取决于 VPS 带宽、路由、丢包、拥塞、客户端实现和目标网站。
- IP 是否被封锁并不只由协议决定；IP/ASN 声誉、机房和线路等因素同样重要。任何人都无法保证 IP 永不被封。

## 部署注意事项

1. 建议先在一台测试 VPS 上完成安装、证书签发、客户端握手、回落测试和更新测试，再部署到正式节点。
2. 不要未经检查就在承载复杂 Xray、Nginx 或防火墙业务的服务器上运行。
3. 本地防火墙与云厂商安全组是两套独立规则，必须分别检查。
4. 安装或更新 Xray 会影响同一进程承载的其他业务，维护前应安排窗口。
5. 使用者应自行确认部署和使用符合所在地适用法律法规。

## 参考文档

- [Xray-core](https://github.com/XTLS/Xray-core)
- [Xray-install](https://github.com/XTLS/Xray-install)
- [Xray REALITY 配置文档](https://xtls.github.io/config/transports/reality.html)
- [Mihomo REALITY 配置文档](https://wiki.metacubex.one/config/proxies/tls/#reality-opts)
