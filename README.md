# VLESS + REALITY + Vision 自动安装脚本

**系统：** Debian / Ubuntu（systemd）  
**架构：** amd64 / arm64  
**协议：** VLESS + REALITY + Vision，TCP 443

本项目只负责 **VLESS + REALITY + Vision**，不安装或配置 HY2。

## 版本修正记录

- `3.0.2`：证书密钥由 `ec-256` 改为 `ec-384`，兼容 acme.sh 3.1.8 及后续版本的默认安全策略；同时修复首次签发失败后可能留下域名配置文件、导致再次运行误走 `--renew` 的重试问题。

## 1. 本版本采用的结构：自己的域名 + 自己的网站（self-steal）

每台 VPS 使用自己的 Cloudflare 二级域名，例如 `nl01.example.com`。Cloudflare DNS 记录保持 **DNS only（灰云）**，A/AAAA 指向这台 VPS。

| 项目 | 配置 |
|---|---|
| 客户端 Address / Server | VPS 公网 IP（IPv4 或 IPv6） |
| 客户端 Port | TCP `443` |
| 客户端 SNI / ServerName | 自己的 CF 二级域名，例如 `nl01.example.com` |
| 服务端 `serverNames` | 与客户端 SNI 相同的自有域名 |
| 服务端 REALITY `target` | `127.0.0.1:8443` |
| 回落网站 | 本机 Nginx，监听 `127.0.0.1:8443` |
| 网站证书 | Let's Encrypt ECDSA P-384 证书，SAN 覆盖自有域名 |

工作方式：

1. 客户端实际连接 VPS 公网 IP 的 TCP 443，连接地址不是域名。
2. TLS SNI 使用自己的 CF 二级域名。
3. 合法 REALITY 请求由 Xray 处理为 VLESS + Vision。
4. 未通过 REALITY 认证的连接由 Xray 转发到 `127.0.0.1:8443`，由 Nginx 返回使用自有域名证书的本机网站。
5. Nginx 只绑定 `127.0.0.1`，不会在公网开放 8443；Nginx 也会对非指定 SNI 返回关闭响应。

`target` 与客户端连接地址不是同一个概念：**客户端 Address 填 VPS IP；服务端 target 填本机回落网站 `127.0.0.1:8443`。**

## 2. Cloudflare 和证书准备

在 Cloudflare DNS 中为这台 VPS 配置：

- A 记录指向 VPS 公网 IPv4。
- 有公网 IPv6 且计划使用 IPv6 时，再配置 AAAA 记录指向 VPS 公网 IPv6。
- 记录状态设为 **DNS only（灰云）**，不要代理到 Cloudflare CDN。

**不需要 Cloudflare API Token。** 证书使用 Let's Encrypt 的 HTTP-01 验证，密钥类型固定为 ECDSA P-384（acme.sh 参数 `--keylength ec-384`）：acme.sh 在本机网站目录临时写入验证文件，Let's Encrypt 通过 `http://你的域名/.well-known/acme-challenge/...` 从公网 TCP 80 读取它。Cloudflare 只负责普通 DNS 解析，脚本不会调用 Cloudflare API，也不会修改你的 A/AAAA 记录或灰云/橙云状态。

因此需要满足：

- 域名 A 记录指向 VPS IPv4；启用 IPv6 时，AAAA 记录指向 VPS IPv6。
- Cloudflare 记录保持 DNS only（灰云）。
- VPS 云安全组和系统防火墙放行 TCP 80。
- TCP 80 没有被 Apache 等其他程序占用；若已有 Nginx，脚本会增加独立的 ACME 验证 server 配置。

Nginx 的公网 TCP 80 只允许访问 ACME 验证路径 `/.well-known/acme-challenge/`，其他 HTTP 路径返回 404。证书自动续期继续使用同一个 webroot；续期后自动 reload Nginx。acme.sh 会安装每日检查任务。

## 3. 固定端口与防火墙行为

| 端口 | 协议 | 用途 | 脚本行为 |
|---|---|---|---|
| `10085` | TCP | SSH | 防火墙放行；不修改 sshd 配置 |
| `443` | TCP | VLESS + REALITY | 防火墙放行，Xray 监听 |
| `8443` | TCP | Nginx 本机回落网站 | 仅监听 `127.0.0.1`，不对公网开放 |
| `80` | TCP | Let's Encrypt HTTP-01 证书签发/续期 | 公网监听；只响应 ACME challenge，其余路径返回 404 |
| `443` | UDP | 不属于本项目 | 完全不检查、不开放、不关闭、不修改 |

脚本使用独立的 iptables / ip6tables 链，只管理 TCP 10085、TCP 80、TCP 443 和 ICMP Echo Request 规则；不清空 INPUT，不修改 INPUT 默认策略，也不保存或覆盖系统全局防火墙规则。IPv6 只阻断 Echo Request，不阻断其他必要 ICMPv6 报文。

脚本不会修改 SSH 端口或 sshd 配置。运行前必须确认 VPS 的 SSH 服务实际监听 TCP 10085，否则可能造成无法远程登录。云厂商安全组也需要单独放行 TCP 80、TCP 10085 和 TCP 443。

## 4. Xray 安装和自动更新

- 使用 XTLS 官方 Xray-install 安装/更新 Xray-core。
- 自动生成 REALITY X25519 密钥、shortId 和 VLESS UUID。
- 支持 1–100 个客户端账号，每个账号独立 UUID 和备注。
- 生成客户端 VLESS 分享链接和 PNG 二维码；分享链接的 Address 只使用 VPS IP，SNI 使用自有域名。
- 只管理 `vless-reality-v4-in` / `vless-reality-v6-in` 两个专属 inbound tag，保留其他 inbound、outbound、routing、log 和其他顶层配置。
- 重复运行时复用已有密钥、shortId 和 UUID；不会静默删除现有客户端。
- Xray 配置会先运行 `xray run -test`，通过后才替换配置。
- 使用官方安装脚本的 `--no-update-service` 选项，已有 Xray systemd 服务文件不会被覆盖；首次安装时若服务文件缺失，仍会按官方脚本创建。
- 每周日 VPS 本地时间 `04:20` 自动更新，随机延迟最多 30 分钟。
- 更新前备份 Xray 二进制和配置；更新后先做配置测试，再重启服务；失败时恢复旧二进制/配置并尝试重启旧版本。

注意：自动更新会重启 Xray 服务。如果同一个 Xray 进程承载其他协议/入站，它们也可能短暂中断；脚本不会修改其他协议配置。

## 5. 安装

确认仓库中的脚本文件名为 `vless-reality-auto-install.sh`，在 Debian/Ubuntu VPS 上以 root 执行：

```bash
apt-get update && apt-get install -y curl ca-certificates && bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh")
```

也可以先下载再执行：

```bash
curl -fL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" -o /root/vless-reality-auto-install.sh
bash /root/vless-reality-auto-install.sh
```

执行时会依次询问：

1. IPv4 / IPv6 / 双栈。
2. 本台 VPS 的 CF 二级域名。
3. Let's Encrypt 通知邮箱（可留空）。
4. 客户端 UUID 总数（1–100，默认 1）。
5. 客户端备注前缀。

脚本不再让你输入第三方 REALITY 目标站点。自有域名同时用于客户端 SNI、服务端 `serverNames` 和本机网站证书。

## 6. 文件和服务位置

| 内容 | 路径 / 名称 |
|---|---|
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| 私钥、UUID、shortId 状态 | `/root/vless-reality/state.json` |
| 分享链接和二维码 | `/root/vless-reality/share/` |
| 配置与更新备份 | `/root/vless-reality/backups/` |
| Nginx 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| Nginx HTTP-01 验证配置 | `/etc/nginx/conf.d/vless-reality-acme-http.conf` |
| 回落网站目录 | `/var/www/vless-reality/` |

首次安装会在该目录创建一个简单的默认首页；后续重跑脚本不会覆盖你自定义的 `index.html`。你可以把自己的网站静态文件放入此目录。

| 证书部署目录 | `/etc/nginx/ssl/vless-reality/<域名>/` |
| acme.sh 配置及续期任务 | `/root/.acme.sh/` |
| 防火墙应用脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙 systemd 服务 | `vless-reality-firewall.service` |
| Xray 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| Xray 更新 timer | `vless-reality-xray-update.timer` |

`state.json`、Xray 配置、证书私钥、acme.sh 配置和分享目录都包含敏感信息。不要上传到公开 GitHub 或公开分享。

## 7. 常用管理命令

```bash
# Xray 状态与日志
systemctl status xray --no-pager
journalctl -u xray -n 100 --no-pager

# Xray 配置检查
/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json

# Xray 自动更新 timer
systemctl status vless-reality-xray-update.timer --no-pager
systemctl list-timers vless-reality-xray-update.timer

# Nginx 回落网站和 HTTP-01 验证站点
systemctl status nginx --no-pager
nginx -t
ss -lntp | grep -E ':(80|8443)'

# 本机自检（应能通过证书校验并返回网页）
curl --resolve '你的域名:8443:127.0.0.1' 'https://你的域名:8443/'

# 防火墙专属链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN

# 公网服务监听（不应看到公网 8443 监听）
ss -lntp | grep -E ':(443|10085|8443)'
```

## 8. 安全边界和限制

- 本脚本不是完整主机防火墙方案；只管理自己的 iptables 链，不关闭其他端口，也不修改 INPUT 默认策略。
- 不会修改云厂商安全组、sshd 配置或 SSH 端口。
- TCP 80 对公网开放，只用于 Let's Encrypt HTTP-01 验证；其他路径返回 404。不开放公网 TCP 8443，也不处理 UDP 443。
- 如果原 Xray 配置没有出站，会添加 `freedom`，客户端流量直接从 VPS 出口；如果已有 outbounds/routing，则保留原配置，实际出口由原配置决定。
- 不安装 HY2，不配置 SOCKS5 住宅落地，不负责 Xray 上游 SOCKS5 或链式代理。
- 如果系统已有 Nginx，脚本只增加自己的 `conf.d` 配置，不会删除已有站点；如果本机 8443 已被其他程序占用，会停止并提示，不会杀进程。
- 如果发现 `/etc/nginx/conf.d/vless-reality-fallback.conf` 已存在但不是本脚本创建，脚本会停止，不覆盖该文件。
- 如果发现 TCP 443 已由非本脚本管理的服务占用，脚本会停止，不会擅自停止或覆盖其他服务。
- 若发现旧版同名 Xray 入站但没有本脚本的 `state.json`，脚本会停止，避免猜测或重置旧密钥/UUID。
- REALITY 不等于保证永远不被识别或封锁；本项目实现的是自有域名 SNI + 自建 TLS 回落网站，实际可用性仍取决于线路、域名解析和服务器状态。

## 9. 官方资料

- [Xray-core](https://github.com/XTLS/Xray-core)
- [Xray-install](https://github.com/XTLS/Xray-install)
- [Xray REALITY 配置文档](https://xtls.github.io/config/transports/reality.html)
- [acme.sh](https://github.com/acmesh-official/acme.sh)
- [Let's Encrypt Challenge Types（HTTP-01 使用 TCP 80）](https://letsencrypt.org/docs/challenge-types/)

