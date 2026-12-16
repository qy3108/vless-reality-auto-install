# VLESS + REALITY + Vision 自动安装脚本

**版本：** `2.0.0`  
**系统：** Debian / Ubuntu（systemd）  
**架构：** amd64 / arm64  
**协议：** VLESS + REALITY + Vision，TCP 443

这是一个通用的 VPS 入站安装脚本。每台 VPS 独立运行一次，安装时输入该 VPS 自己的 Cloudflare 二级域名、IP 地址族和 REALITY 目标站点。脚本不绑定特定域名、不限制 VPS 数量。

> **证书说明：VLESS + REALITY 不需要为 VPS 域名申请 SSL 证书。** 本项目不安装 Certbot/Nginx，不申请 Let's Encrypt 证书，不需要 Cloudflare API Token，也不开放 TCP 80。

## 1. 网络和域名设计

每台 VPS 使用一个自己的 CF 二级域名，DNS 记录设为 **DNS only（灰云）**：

| VPS | 客户端连接域名 | DNS 记录 |
|---|---|---|
| VPS 1 | `a.abc.com` | A/AAAA 指向 VPS 1 |
| VPS 2 | `b.abc.com` | A/AAAA 指向 VPS 2 |
| VPS 3 | `c.abc.com` | A/AAAA 指向 VPS 3 |

需要严格区分两个域名：

- **连接域名**：你自己的 CF 二级域名，例如 `a.abc.com`。客户端用它连接 VPS，脚本会检查所选 A/AAAA 记录是否指向当前 VPS。
- **REALITY 目标域名 / SNI**：另行输入的真实 TLS 目标站点域名。脚本把它配置为 `target: 目标域名:443`，并写入 `serverNames`。它不是你的 VPS 连接域名。

REALITY 不使用你为 VPS 申请的证书，但仍然需要配置可用的目标站点。目标站点应能从 VPS 访问 TCP 443，且其 TLS 证书覆盖所填写的 SNI。任何目标域名都不能保证永远不受网络干扰或封锁。

## 2. 固定参数

| 项目 | 设置 |
|---|---|
| 入站协议 | VLESS + REALITY + Vision |
| 传输 | TCP（Xray `network: raw`） |
| 入站端口 | TCP `443` |
| Flow | `xtls-rprx-vision` |
| SSH 防火墙放行 | TCP `10085` |
| 地址族 | IPv4 / IPv6 / 双栈，安装时选择 |
| VPS 连接域名 | 每台 VPS 运行时输入自己的 CF 子域名 |
| REALITY SNI / dest | 每台 VPS 运行时输入目标域名；dest 自动使用 `域名:443` |
| 证书 | 不需要 |
| TCP 80 | 不开放、不使用 |
| UDP 443 | 完全不处理：不检查、不开放、不关闭、不修改 |
| 上游 SOCKS5 | 不安装、不配置 |
| 默认出站 | 无既有出站时添加 Xray `freedom`（VPS 直连）；已有 outbounds/routing 则保留 |

## 3. 功能清单

### 安装和参数配置

- 检查 root、systemd、Debian/Ubuntu 和 amd64/arm64 环境。
- 自动安装 curl、CA 证书、OpenSSL、Python 3、iproute2、iptables、qrencode 等依赖。
- 自动探测公网 IPv4 / IPv6，允许选择 IPv4、IPv6 或双栈，并可手动确认地址。
- 每台 VPS 单独输入自己的连接域名；支持不同主域名和任意数量的 VPS。
- 检查连接域名 DNS 的 A/AAAA 记录是否匹配本次选择的 VPS 地址。
- 单独输入 REALITY 目标域名，生成 `dest` 和 `serverNames` 配置。
- 固定 TCP 443，不因端口占用而擅自改端口。

### Xray / REALITY

- 使用 XTLS 官方 Xray-install 安装 Xray-core（首次安装时）。
- 自动生成 REALITY X25519 密钥和 shortId。
- 自动生成 VLESS UUID，支持 1–100 个客户端账号。
- 每个客户端使用独立 UUID 和备注，便于分配与撤销。
- 生成客户端 VLESS 分享链接和 PNG 二维码。
- 连接地址使用用户自己的 CF 二级域名；REALITY SNI 使用单独输入的目标域名。
- 对 Xray 配置执行 `xray run -test`，通过后才替换配置。
- 只管理 `vless-reality-v4-in` / `vless-reality-v6-in` 两个专属 tag；保留其他 inbound、outbound、routing、log 和其他顶层配置。
- 密钥、UUID 和 shortId 保存在 root 私有状态文件中；重复运行时复用，不重新生成已有账号。
- 如果发现旧版同名入站但没有本脚本状态文件，会安全停止，避免静默覆盖旧密钥或 UUID。
- 已存在的另一个地址族入站不会因为本次只选 IPv4 或 IPv6 而被删除。

### 防火墙

- 使用 iptables / ip6tables 的专属 `VLESS_REALITY_IN` 链，只添加自己的规则。
- 放行 TCP 10085 和 TCP 443。
- 阻断 IPv4 ICMP Echo Request 和 IPv6 ICMPv6 Echo Request（即外网 Ping 请求）。
- 不关闭其他 ICMPv6 类型，保留 IPv6 邻居发现、路径 MTU 等必要报文。
- 不修改 INPUT 默认策略，不清空 INPUT，不 flush 其他链，不安装/调用 `iptables-persistent` 去保存整套全局规则。
- 安装专属 systemd oneshot 服务，在开机时重新应用本项目自己的防火墙规则。
- 不修改 sshd 配置或 SSH 端口；只放行 TCP 10085。请确认 VPS 实际 SSH 端口确实是 10085，避免误锁 SSH。
- 不修改云厂商安全组。需要在 VPS 提供商控制台另外放行 TCP 10085、TCP 443。

### Xray 自动更新

- 安装每周自动更新的 systemd timer（周日 04:20，带随机延迟）。
- 更新前备份 Xray 二进制和配置。
- 通过 XTLS 官方安装脚本更新 Xray-core。
- 更新后先执行 Xray 配置测试，再重启服务。
- 更新或重启失败时尝试恢复旧二进制和配置。
- **注意：** Xray-core 更新会重启整个 Xray 服务。如果同一 Xray 进程还承载其他协议/入站，它们也可能短暂中断；脚本不会替你修改其他协议配置。

## 4. 安装前准备

1. VPS 使用 Debian 或 Ubuntu，具有 root 权限和 systemd。
2. 在 Cloudflare DNS 中为本台 VPS 创建 A 记录，或按需要创建 AAAA 记录，指向本台 VPS 公网地址。
3. 记录状态设为 **DNS only（灰云）**，不要启用 Cloudflare 代理。
4. 确认 VPS 云安全组/云防火墙允许 TCP 10085 和 TCP 443。
5. 确认 VPS 的 SSH 服务实际监听 TCP 10085。脚本不会更改 sshd 配置。
6. 选择一个能从 VPS 访问的 REALITY 目标站点域名。它与自己的 CF 连接域名不是同一个概念。

## 5. 一行安装

建议将本项目文件放入你现有仓库的 `vless-reality/` 子目录，这样不会覆盖仓库根目录现有的 HY2 README 和脚本。仓库当前默认分支为 `main`。

```bash
apt-get update && apt-get install -y curl ca-certificates && bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/hysteria2-auto-install/main/vless-reality/vless-reality-auto-install.sh")
```

也可以先下载再执行：

```bash
curl -fL "https://raw.githubusercontent.com/qy3108/hysteria2-auto-install/main/vless-reality/vless-reality-auto-install.sh" -o /root/vless-reality-auto-install.sh && bash /root/vless-reality-auto-install.sh
```

脚本通过 `bash` 执行，不需要 `chmod +x`。执行时会交互询问：

1. IPv4 / IPv6 / 双栈。
2. 本台 VPS 的 CF 连接域名。
3. REALITY 目标域名 / SNI。
4. 客户端 UUID 总数（1–100，默认 1）。
5. 客户端备注前缀。

## 6. 文件和服务位置

| 内容 | 路径 / 名称 |
|---|---|
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| 私钥、UUID、shortId 状态 | `/root/vless-reality/state.json` |
| 分享链接和二维码 | `/root/vless-reality/share/` |
| 配置与更新备份 | `/root/vless-reality/backups/` |
| 防火墙应用脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙 systemd 服务 | `vless-reality-firewall.service` |
| Xray 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| Xray 更新 timer | `vless-reality-xray-update.timer` |

`state.json`、Xray 配置和分享目录包含私钥或客户端凭据。**不要上传到公开 GitHub，也不要公开分享。**

## 7. 常用管理命令

```bash
# Xray 状态与日志
systemctl status xray --no-pager
journalctl -u xray -n 100 --no-pager

# Xray 配置检查
xray run -test -config /usr/local/etc/xray/config.json

# 自动更新 timer 状态
systemctl status vless-reality-xray-update.timer --no-pager
systemctl list-timers vless-reality-xray-update.timer

# 防火墙专属链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN

# 监听情况（TCP 443；UDP 443 不由本脚本管理）
ss -lntp | grep ':443'
```

## 8. 安全边界与已知限制

- 本脚本只增量管理自己的 Xray 入站和 iptables 专属链，不是完整主机防火墙方案；不会把 INPUT 默认策略改成 DROP，也不会主动关闭其他端口。
- iptables 规则由本项目自己的 systemd 服务在开机时重新应用；不会保存或覆盖系统中其他服务的全局防火墙规则。
- 脚本无法替代云厂商安全组规则，也无法判断 SSH 服务是否一定通过 10085 对外提供服务。
- 如果原 Xray 配置没有出站，脚本会添加 `freedom`，客户端流量直接从 VPS 出口。若原配置已有 outbounds/routing，脚本会保留它们，实际出口由原配置决定。脚本不接入住宅 SOCKS5，也不负责 VPS 到 SOCKS5 落地的转发。
- REALITY 目标站点是否可用、是否被网络干扰，取决于实际线路和目标站点；脚本不承诺免封或永久可用。
- 首次运行如果发现 TCP 443 已被占用，会停止，不会杀进程、停止服务或覆盖其他程序。
- 对旧版安装迁移采取保守策略：若发现旧版同 tag 入站但没有新版 state 文件，会停止并提示备份迁移，不会猜测或重置原凭据。

## 9. 项目范围之外

本项目不负责：

- 安装或配置住宅 SOCKS5、静态住宅 IP、代理落地服务。
- 配置 Xray 的 SOCKS5 上游出站或链式代理。
- 安装 HY2、修改 UDP 443、设置 UDP 端口跳跃。
- 申请或续期 SSL 证书。
- 配置 Cloudflare API Token、DNS 自动修改或 Cloudflare 代理。
- 修改 SSH 端口、sshd 配置或云厂商安全组。

## 10. 官方项目

- Xray-core：<https://github.com/XTLS/Xray-core>
- Xray-install：<https://github.com/XTLS/Xray-install>
- Xray REALITY 配置文档：<https://xtls.github.io/config/transports/reality.html>

### REALITY target 的额外安全提醒

Xray 官方文档指出，未通过 REALITY 身份验证的连接会被转发到 `target`。如果目标站点位于某些 CDN（官方文档举例 Cloudflare CDN）后面，服务器可能意外成为到该 CDN 的端口转发点，带来被扫描后产生额外流量的风险。因此应谨慎选择目标站点，不要把“能访问”当成唯一标准；目标站点的证书/SAN、线路可达性和服务端回落行为都需要确认。详见 [Xray REALITY 官方文档](https://xtls.github.io/config/transports/reality.html)。

## 11. 当前版本验证说明

本次发布前进行了 Bash 语法检查、内嵌 Python 代码编译检查、Xray 配置合并逻辑测试（保留原有其他配置、双栈入站创建、重复运行保留并更新已有地址族），以及防火墙和自动更新子脚本语法检查。尚未在真实 VPS 上执行安装、绑定端口、启动 Xray 或验证具体运营商线路；首次部署请先在一台测试 VPS 验证。
