# VLESS + REALITY + Vision 自动安装脚本

**支持系统：** Debian / Ubuntu（systemd）  
**协议：** VLESS + XTLS Vision + REALITY，TCP 443  
**项目范围：** 只安装和管理本项目的 VLESS + REALITY 入站；不安装 HY2，不配置 SOCKS5 落地。

> 本 README 对应同目录的 `vless-reality-auto-install.sh`。请先把这两个文件放回 GitHub 仓库的正确路径，再使用文中的一键安装命令。不要运行目前仓库中旧的修复生成器。

## 1. 目标架构

每台 VPS 使用自己的 Cloudflare 二级域名，例如 `node01.example.com`。Cloudflare DNS 必须设置为 **DNS only（灰云）**，所选地址族的 A/AAAA 记录直接指向当前 VPS。

| 项目 | 配置 |
|---|---|
| VLESS 入站 | VLESS + `xtls-rprx-vision` + REALITY |
| 公网入口 | TCP `443` |
| 客户端 Address | VPS 公网 IPv4 / IPv6 地址（分享链接按选定地址族生成） |
| 客户端 SNI | 自己的 Cloudflare 二级域名 |
| 服务端 `serverNames` | 自己的 Cloudflare 二级域名 |
| REALITY `target` | `127.0.0.1:8443` |
| 回落服务 | 本机 Nginx，只监听 `127.0.0.1:8443` |
| TLS 证书 | Let's Encrypt ECDSA P-384 |
| 证书验证 | HTTP-01，TCP `80` |
| UDP `443` | 完全不检查、不开放、不关闭、不修改 |

工作流程：

1. 客户端连接 VPS 公网 IP 的 TCP 443，SNI 使用自己的二级域名。
2. 合法 REALITY 握手由 Xray 处理为 VLESS + Vision。
3. 未通过 REALITY 验证的 TLS 流量回落到本机 Nginx `127.0.0.1:8443`。
4. Nginx 使用该二级域名对应的 Let's Encrypt 证书提供自有网站。
5. `8443` 只绑定 loopback，不在公网监听；未知 SNI 会被 Nginx 拒绝。

**注意：客户端 Address 与 REALITY target 不一样。** 客户端 Address 填 VPS 公网 IP；服务端 `target` 固定填本机 `127.0.0.1:8443`；客户端 SNI 和服务端 `serverNames` 才填自己的域名。

## 2. Cloudflare DNS 与证书

在 Cloudflare DNS 中配置：

- A 记录指向当前 VPS 公网 IPv4。
- 使用 IPv6 时，AAAA 记录指向当前 VPS 公网 IPv6。
- 记录状态为 **DNS only（灰云）**，不要使用 Cloudflare 代理（橙云）。

脚本会用系统 DNS 解析结果核对所选地址族的 A/AAAA 是否只指向当前 VPS。若使用 Cloudflare 橙云，通常会解析到 Cloudflare 边缘 IP，检查无法通过。脚本不会调用 Cloudflare API，也不会自动创建 DNS 记录或切换灰云/橙云。

证书由 acme.sh 使用 Let's Encrypt HTTP-01 签发，密钥类型 ECDSA P-384，不需要 Cloudflare API Token。公网 TCP 80 必须可从 Let's Encrypt 验证服务器访问，云厂商安全组也要放行 TCP 80。

脚本会创建一个只响应 `/.well-known/acme-challenge/` 的 Nginx HTTP 站点，其他 HTTP 路径返回 404。证书续期后执行 `systemctl reload nginx.service`。

如果 Nginx 现有配置已经引用同一个域名，脚本会停止并提示检查冲突，不会主动删除你的其他站点。

## 3. 端口与防火墙行为

| 端口 | 协议 | 用途 | 脚本行为 |
|---|---|---|---|
| `10085` | TCP | SSH | 在项目专属 iptables 链中放行；不修改 sshd 配置 |
| `80` | TCP | Let's Encrypt HTTP-01 | 放行；Nginx 只响应 ACME challenge |
| `443` | TCP | VLESS + REALITY | Xray 监听并放行 |
| `8443` | TCP | Nginx TLS 回落 | 只监听 `127.0.0.1`，不对公网开放 |
| `443` | UDP | 不属于本项目 | 完全不检查、不开放、不关闭、不修改 |

脚本使用独立的 `iptables` / `ip6tables` 链，只管理 TCP `10085/80/443` 和 ICMP Echo Request：

- 不清空 INPUT 链，不修改 INPUT 默认策略。
- 不 flush 其他防火墙链。
- 对 TCP `10085/80/443` 执行 ACCEPT；其他流量从项目链 RETURN，继续交给系统原有 INPUT 规则处理。
- IPv4 只丢弃 ICMP Echo Request；IPv6 只丢弃 ICMPv6 Echo Request，不阻断邻居发现、路径 MTU 等其他 ICMPv6 报文。
- 不安装或调用 `iptables-persistent`，不保存整套系统防火墙规则。
- 不修改云厂商安全组。

**这不是完整主机防火墙方案。** 脚本不会主动关闭未列出的其他端口，也不会把 INPUT 默认策略改为 DROP。它只是在现有 INPUT 规则前增加一个项目专属链，允许列出的 TCP 端口，其余流量继续经过原来的规则。

脚本只放行 TCP 10085，不修改 SSH 端口或 sshd 配置。运行前必须确认 SSH 实际监听 TCP 10085，并在云厂商安全组放行 TCP 10085、TCP 80、TCP 443；如果 SSH 实际端口不是 10085，请先自行规划安全组和防火墙，避免失去远程连接。

## 4. Xray 安装、客户端版本和自动更新

### Xray 安装与更新

- 使用 XTLS 官方 `Xray-install` 安装器安装/升级当前正式版；不会固定到某个旧发行版本。
- 脚本要求 Xray-core 至少为 `26.9.8`，低于该版本时会停止。
- 首次安装/升级后先停止 Xray 服务，生成并测试完整配置，再启动服务。
- 官方安装器使用独立的 `xray` 系统用户。脚本将配置目录设为 `root:xray`、`0750`，配置文件设为 `root:xray`、`0640`，确保服务用户可以读取配置。
- 重跑时保留其他 inbound、outbound、routing 规则和其他顶层配置；只替换本项目管理的 VLESS 入站、`block-cn` 出站和本项目自己的大陆拦截规则。
- 如果当前 Xray 配置不是合法 JSON、受管 tag 冲突、`block-cn` tag 已被其他类型出站占用，或自定义路由无法安全合并，脚本会停止，不会猜测覆盖。

### REALITY 最低客户端版本

本脚本在受管 REALITY 入站中显式写入：

```json
"minClientVer": "26.3.27"
```

`26.3.27` 是 Xray-core v26.7.11+ 在省略 `minClientVer` 时采用的最低版本门槛。显式写入是为了让实际门槛清楚，不是把门槛降到旧版本。重复运行时，脚本会读取原有受管 IPv4/IPv6 入站中的 `minClientVer`，并采用它们与 `26.3.27` 中**较高的版本**；不会自动降低此前设定的更高门槛。

REALITY 的 `minClientVer` 检查的是握手中客户端报告的 Xray 版本。部分仍报告 `1.8.2` 等旧版本号的客户端内核可能无法通过新版服务端的最低版本检查；本项目不会为了兼容这类旧握手而把最低门槛改成 `1.0.0`。请使用支持当前 REALITY 版本检查的客户端内核。

### 每周自动更新

- systemd timer 每周日服务器本地时间 `04:20` 触发，随机延迟最多 30 分钟。
- 使用 XTLS 官方安装器更新 Xray-core，并更新 GeoIP Full / GeoSite Expanded 数据。
- 更新前备份 Xray 二进制、当前配置和 Geo 数据。
- 更新后检查最低 Xray 版本、Geo 数据文件、执行 `xray run -test`；服务原本运行时才重启。
- 更新失败时恢复备份并尝试恢复原服务状态。
- 备份保存在 `/root/vless-reality/backups/`。当前脚本不自动删除历史备份，请定期检查磁盘空间，确认不再需要后再手动清理。

自动更新会重启整个 Xray 服务；同一 Xray 进程承载的其他协议/入站可能短暂中断。脚本不会主动修改其他协议配置，但升级的 Xray-core 版本仍可能带来上游兼容性变化。

## 5. 中国大陆目的地址拦截

脚本增加一个 `block-cn` blackhole 出站，并在本项目 VLESS 入站的普通路由规则之前放置：

- `geosite:cn`：匹配中国大陆域名。
- `geoip:cn`：匹配中国大陆 IPv4 / IPv6 目的地址。

命中后流量送入 `blackhole` 丢弃。脚本将全局 `routing.domainStrategy` 设为 `IPOnDemand`，确保路由处理到 `geoip:cn` 条件时，必要时解析域名再判断目的 IP，避免 `IPIfNonMatch` 因其他域名规则已匹配而跳过 IP 判断。

**影响范围要区分清楚：**

- 拦截的是经本脚本管理的 VLESS 入站访问中国大陆目的地址的代理流量。
- 不拦截 VPS 自身系统进程访问中国大陆。
- 不拦截其他 Xray 入站的流量。
- 这不是 DNS 防泄漏或 DNS 污染防护方案。
- `domainStrategy` 是 Xray 全局设置，设为 `IPOnDemand` 也会影响其他入站/路由规则遇到 IP 条件时的域名解析行为。

如果现有配置包含 `routing.script`，脚本会停止自动合并，以免无法确认大陆规则是否能按预期生效。

首次安装和每周自动更新都会调用官方安装器的 `update-geodata` 更新 `geoip.dat` 和 `geosite.dat`。

## 6. 安装前准备

1. 系统为 Debian / Ubuntu，具备 root 权限和 systemd。
2. 为当前 VPS 的 Cloudflare 二级域名创建 A 记录；使用 IPv6 时按需创建 AAAA 记录。
3. DNS 记录使用 DNS only（灰云），并确保解析地址与 VPS 公网 IP 匹配。
4. 云厂商安全组允许 TCP 80、TCP 10085、TCP 443。
5. 确认 SSH 服务实际监听 TCP 10085。脚本不会修改 sshd 配置。
6. 如果已安装 Nginx，确保没有其他站点占用同一域名；本机 TCP 8443 需可供本脚本 Nginx 使用。
7. 域名 HTTP-01 验证期间必须能从公网访问 TCP 80。

## 7. 安装

**先把本脚本和本 README 提交到 GitHub 仓库正确路径后，再使用下面的命令。当前仓库在线脚本若仍是修复生成器，不要执行旧的 raw URL。**

以 root 登录 VPS：

```bash
apt-get update && apt-get install -y curl ca-certificates && bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh")
```

建议先下载并检查，再执行：

```bash
curl -fL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" \
  -o /root/vless-reality-auto-install.sh
bash -n /root/vless-reality-auto-install.sh
bash /root/vless-reality-auto-install.sh
```

运行时会询问：

1. 监听地址族：IPv4、IPv6 或双栈。
2. 当前 VPS 的 Cloudflare 二级域名。
3. Let's Encrypt 通知邮箱（可留空）。
4. 客户端 UUID 总数（1–100；已有账号不会自动删除）。
5. 客户端备注前缀。

脚本会检查 A/AAAA 解析，并检测 TCP 80、443、8443 冲突。它不会自动修改 Cloudflare DNS、云安全组、sshd 或其他 Nginx 站点。

双栈模式使用一个 Xray 通配监听，不会创建两个争抢相同 TCP 443 的入站；纯 IPv6 模式会设置 `sockopt.v6only=true`。分享链接中的 Address 使用 VPS 公网 IP，SNI 使用你的域名。

## 8. 文件位置

| 内容 | 路径 |
|---|---|
| Xray 二进制 | `/usr/local/bin/xray` |
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| GeoIP / GeoSite | `/usr/local/share/xray/geoip.dat`、`geosite.dat` |
| 私钥、UUID、shortId | `/root/vless-reality/state.json` |
| 分享链接、PNG 二维码 | `/root/vless-reality/share/` |
| 安装与更新备份 | `/root/vless-reality/backups/` |
| Nginx 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| Nginx HTTP-01 配置 | `/etc/nginx/conf.d/vless-reality-acme-http.conf` |
| 回落网站目录 | `/var/www/vless-reality/` |
| 证书私钥 | `/etc/nginx/ssl/vless-reality/<域名>.key` |
| 证书 fullchain | `/etc/nginx/ssl/vless-reality/<域名>.fullchain.pem` |
| acme.sh | `/root/.acme.sh/` |
| 防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙服务 | `vless-reality-firewall.service` |
| Xray 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| Xray 更新服务 | `vless-reality-xray-update.service` |
| Xray 更新 timer | `vless-reality-xray-update.timer` |

每个客户端和地址族会生成 `.txt` 分享链接与 `.png` 二维码。PNG 使用 `qrencode -s 10 -m 4 -l H`，即较大的模块、四模块静区和高纠错级别。脚本不把终端字符二维码当作正式扫描文件，正式使用请扫描对应 PNG。

`state.json`、Xray 配置、TLS 私钥、acme.sh 配置和分享目录包含敏感信息，**不要上传到公开 GitHub，也不要公开分享**。

首次运行会建立默认网站首页；重复运行不会覆盖已经存在的 `/var/www/vless-reality/index.html`，你也可以把自己的静态网站放进该目录。

## 9. 常用检查命令

```bash
# Xray 状态与日志
systemctl status xray --no-pager -l
journalctl -u xray -n 100 --no-pager

# Xray 配置检查
/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json

# Geo 数据文件
ls -lh /usr/local/share/xray/geoip.dat /usr/local/share/xray/geosite.dat

# 自动更新 timer
systemctl status vless-reality-xray-update.timer --no-pager
systemctl list-timers vless-reality-xray-update.timer

# Nginx 和监听情况
systemctl status nginx --no-pager
nginx -t
ss -lntp | grep -E ':(80|443|8443|10085)'

# 本机 TLS 回落网站自检（将域名替换为实际域名）
curl --resolve '你的域名:8443:127.0.0.1' 'https://你的域名:8443/'

# 项目专属防火墙链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN
```

检查公网监听时，Nginx 的 8443 不应显示公网地址，只应看到 `127.0.0.1:8443`。

## 10. 限制与安全边界

- 本脚本不是完整主机防火墙方案，不关闭其他端口，不修改 INPUT 默认策略。
- 不修改云安全组、SSH 端口或 sshd 配置。
- TCP 80 用于 HTTP-01；TCP 8443 只监听 loopback；UDP 443 完全不处理。
- 如果原 Xray 配置没有普通出站，脚本会添加 `direct` freedom 作为默认出站；已有出站则保留，实际出站以现有路由规则为准。
- 大陆拦截只针对本项目管理的 VLESS 入站，不过滤 VPS 系统进程或其他 Xray 入站。
- REALITY、自有网站和证书不能保证 VPS IP 永不被干扰或封锁；脚本不承诺免封或永久可用。
- 如果 TCP 443、TCP 80 或本机 TCP 8443 被非本项目服务占用，脚本会停止，不会杀进程。
- 如果发现旧版本项目 inbound tag 但缺少 `/root/vless-reality/state.json`，脚本会停止，避免重新生成密钥并造成现有客户端失效。
- 如果 TCP 443 已由 Xray 监听，但现有配置没有本脚本的 `vless-reality-v4-in` / `vless-reality-v6-in` tag，脚本会停止，不会擅自覆盖未知入站。你已有旧版本安装时，先备份并核对现有 `/usr/local/etc/xray/config.json` 与 `/root/vless-reality/state.json`；不要直接在生产 VPS 上盲目重跑。

## 11. 官方文档

- Xray-core：<https://github.com/XTLS/Xray-core>
- Xray-install：<https://github.com/XTLS/Xray-install>
- Xray REALITY 配置：<https://xtls.github.io/config/transports/reality.html>
- Xray 入站和 sockopt：<https://xtls.github.io/config/inbound.html>
- Xray Geo 数据：<https://xtls.github.io/config/geodata.html>
- XTLS Xray-rules-dat：<https://github.com/XTLS/Xray-rules-dat>
