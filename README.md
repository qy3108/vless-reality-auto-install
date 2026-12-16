# VLESS + REALITY + Vision 自动安装脚本

**系统：** Debian / Ubuntu（systemd）  
**架构：** x86_64 / amd64、aarch64 / arm64  
**协议：** VLESS + REALITY + Vision，TCP 443  
**项目范围：** 仅安装和管理 VLESS + REALITY + Vision；不安装 HY2，不配置 SOCKS5 落地。

本项目按每台 VPS 独立配置设计。每台 VPS 使用自己的 Cloudflare 二级域名，脚本自动配置本机 Nginx TLS 回落网站、Let's Encrypt 证书、Xray 入站、分享链接和二维码。

## 1. 架构：自己的域名 + 自己的网站（self-steal）

每台 VPS 使用一个自己的 CF 二级域名，例如 `ak01.example.com`。Cloudflare DNS 必须设置为 **DNS only（灰云）**，A/AAAA 指向当前 VPS。

| 项目 | 配置 |
|---|---|
| 客户端 Address / Server | VPS 公网 IP，不使用域名 |
| 客户端 Port | TCP `443` |
| 客户端 SNI / ServerName | 自己的 CF 二级域名 |
| 服务端 REALITY `serverNames` | 自己的 CF 二级域名 |
| 服务端 REALITY `target` | `127.0.0.1:8443` |
| 本机回落网站 | Nginx，监听 `127.0.0.1:8443` |
| TLS 证书 | Let's Encrypt ECDSA P-384，SAN 覆盖自有域名 |
| 公网 HTTP 验证 | TCP `80`，只提供 ACME challenge，其余路径返回 404 |

工作流程：

1. 客户端连接 VPS 公网 IP 的 TCP 443。
2. TLS SNI 使用自己的 CF 二级域名。
3. 合法 REALITY 请求由 Xray 处理为 VLESS + Vision。
4. 未通过 REALITY 认证的 TLS 请求回落到本机 `127.0.0.1:8443`，由 Nginx 返回使用自有域名证书的网站。
5. Nginx 的 8443 只绑定 loopback，不对公网监听；Nginx 只接受指定 SNI。

`target` 和客户端 Address 不是同一个概念：**客户端 Address 填 VPS 公网 IP；服务端 target 填 `127.0.0.1:8443`。**

## 2. Cloudflare DNS 与证书准备

在 Cloudflare DNS 中为当前 VPS 配置：

- A 记录指向当前 VPS 公网 IPv4。
- 计划使用 IPv6 时，再配置 AAAA 记录指向当前 VPS 公网 IPv6。
- 记录状态保持 **DNS only（灰云）**，不要启用 Cloudflare 代理。

证书通过 acme.sh 使用 Let's Encrypt HTTP-01 签发，密钥类型为 ECDSA P-384。**不需要 Cloudflare API Token**，脚本不会调用 Cloudflare API，也不会自动修改 DNS 记录或灰云/橙云状态。

必须满足：

- 所选地址族的 DNS 记录指向本 VPS。
- 公网 TCP 80 可从 Let's Encrypt 验证服务器访问。
- 云安全组和系统防火墙允许 TCP 80。
- TCP 80 没有被 Apache 等非 Nginx 服务占用。

证书由 acme.sh 自动续期；续期后执行 `systemctl reload nginx.service`。Nginx 的 HTTP-01 站点只响应 `/.well-known/acme-challenge/`，其他 HTTP 路径返回 404。

脚本会检查域名解析是否包含所选 VPS 公网 IP。Cloudflare 橙云通常会解析为 Cloudflare 边缘 IP，因此无法通过该检查；请先切换为灰云。

## 3. 端口和防火墙行为

| 端口 | 协议 | 用途 | 脚本行为 |
|---|---|---|---|
| `10085` | TCP | SSH | 在专属 iptables 链中放行；不修改 sshd 配置 |
| `80` | TCP | Let's Encrypt HTTP-01 | 放行；Nginx 只响应 ACME challenge |
| `443` | TCP | VLESS + REALITY | Xray 监听并放行 |
| `8443` | TCP | Nginx TLS 回落网站 | 只监听 `127.0.0.1`，不对公网开放 |
| `443` | UDP | 不属于本项目 | 完全不检查、不开放、不关闭、不修改 |

脚本使用独立的 `iptables` / `ip6tables` 链，只管理 TCP `10085/80/443` 和 ICMP Echo Request：

- 不清空 INPUT 链。
- 不修改 INPUT 默认策略。
- 不 flush 其他防火墙链。
- 不安装或调用 `iptables-persistent` 保存整套系统规则。
- IPv6 仅阻断 ICMPv6 Echo Request，不阻断邻居发现、路径 MTU 等其他 ICMPv6 报文。
- 不修改云厂商安全组。

**重要：**脚本只在防火墙中放行 TCP 10085，不会修改 SSH 端口或 sshd 配置。运行前请确认 VPS 实际 SSH 服务确实监听 TCP 10085，并在云安全组放行 TCP 10085、TCP 80、TCP 443，避免误锁 SSH。

这不是完整主机防火墙方案。脚本不会主动关闭未列出的其他端口，也不会把 INPUT 默认策略改为 DROP。iptables 规则不负责拦截 VPS 主机主动发起的中国大陆目的地址连接。

## 4. Xray、REALITY 客户端版本和 Geo 数据

### Xray 安装与更新

- 使用 XTLS 官方 `Xray-install` 脚本安装/升级 Xray-core 正式版。
- 安装脚本要求 Xray-core 至少为 `26.9.8`；低于该版本时会尝试安装当前正式版，仍不满足则停止。
- 已安装 Xray 时，升级使用 `--manually-restart-later`，避免官方安装器提前重启正在运行的服务。
- 首次安装时，官方安装器会创建服务并尝试启动；脚本会在安装器返回后停止该服务。随后生成正式配置并执行 `xray run -test`，只有测试通过、正式配置写入后才启动 Xray。
- 如果配置测试或后续安装步骤失败，脚本会恢复安装前备份的 Xray 二进制、配置和 Geo 数据；如果安装前 Xray 服务正在运行，会尝试恢复后重新启动旧服务。
- 重复运行时保留其他 inbound、outbound、routing、log 和其他顶层配置；只更新本项目管理的两个 inbound tag、`block-cn` 出站及本项目管理的中国大陆规则。

### REALITY 最低客户端版本

本项目管理的 REALITY 入站会显式写入：

```json
"minClientVer": "26.3.27"
```

脚本以 `26.3.27` 作为最低基线，并读取当前本项目管理的 IPv4/IPv6 REALITY 入站中已有的 `minClientVer`。若任一已有值高于 `26.3.27`，会把较高值保留下来，并将最高值应用到本项目管理的入站；不会因重跑脚本而降低已有的较高版本门槛。格式不合法的既有版本值会导致脚本停止，避免静默覆盖。

`26.3.27` 是 Xray-core v26.7.11 起对未填写 `minClientVer` 的 REALITY 配置采用的默认最低客户端版本。本脚本明确写入该值，避免依赖隐式默认值，也不会为了兼容旧客户端而改成 `1.0.0` 等更低门槛。

客户端 REALITY 握手中报告的版本必须达到最终配置的最低值。仍报告 `1.8.2` 等旧版本号的客户端（例如部分 Mihomo / Clash Meta 构建）可能无法通过 REALITY 验证，即使域名、UUID、Public Key 和 Short ID 都正确。应升级客户端内核；本项目不会为了兼容旧握手而降低服务端门槛。

`minClientVer` 检查的是 REALITY 握手中客户端报告的 Xray 版本，不等于检查客户端软件名称或浏览器指纹。客户端是否兼容，应以实际内核版本和 REALITY 握手实现为准。

### 中国大陆目的地址拦截

脚本会增加一个 `block-cn` blackhole 出站，并在本项目管理的 VLESS 入站规则前置两条路由：

- `geosite:cn`：匹配中国大陆域名。
- `geoip:cn`：匹配中国大陆 IPv4 / IPv6 目的地址。

两条规则分别匹配域名和 IP，命中后交给 `blackhole` 丢弃。为了让 `geoip:cn` 规则能在规则匹配过程中按需解析域名，脚本会将全局 `routing.domainStrategy` 设为 `IPOnDemand`，并把中国大陆拦截规则放在其他普通路由规则之前。

**重要影响：**`domainStrategy` 是 Xray 的全局路由设置，不只作用于本项目 VLESS 入站。设置为 `IPOnDemand` 后，其他入站/规则在遇到 IP 条件时也可能触发域名解析。中国大陆拦截规则本身仍通过 `inboundTag` 限定为本项目管理的 VLESS 入站。如果现有配置依赖特殊的域名解析/路由行为，部署前应检查这一全局设置。

脚本调用官方安装器的 `update-geodata`，更新 GeoIP Full 和 GeoSite Expanded 数据：首次配置时更新，每周 Xray 自动更新时再次更新，并在更新失败时恢复旧数据库。

**拦截范围：**只作用于通过本脚本管理的 VLESS 入站代理访问中国大陆目的地址的流量。它不屏蔽 VPS 上其他系统进程访问中国大陆，也不等于 DNS 防泄漏方案。

若现有 Xray 配置使用 `routing.script` 接管路由，脚本会停止自动合并，避免误报中国大陆拦截已经生效。

## 5. 安装前准备

1. 使用 Debian / Ubuntu，具有 root 权限和 systemd。
2. 在 Cloudflare DNS 中为本 VPS 创建 A 记录；使用 IPv6 时按需创建 AAAA 记录。
3. DNS 记录设为 DNS only（灰云）。
4. 云安全组允许 TCP 80、TCP 10085、TCP 443。
5. 确认 SSH 服务实际监听 TCP 10085；脚本不会修改 sshd 配置。
6. 如果已安装 Nginx，确保 TCP 80 和本机 TCP 8443 没有与其他服务冲突。脚本不会删除已有 Nginx 站点。

## 6. 一行安装

以 root 登录 VPS 后执行：

```bash
apt-get update && apt-get install -y curl ca-certificates && bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh")
```

也可以先下载、做语法检查，再执行：

```bash
curl -fL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" \
  -o /root/vless-reality-auto-install.sh
bash -n /root/vless-reality-auto-install.sh
bash /root/vless-reality-auto-install.sh
```

运行时会询问：

1. 监听地址族：IPv4、IPv6 或双栈。
2. 当前 VPS 的 CF 二级域名。
3. Let's Encrypt 通知邮箱（可留空）。
4. 当前 VPS 的客户端 UUID 总数（1–100，默认 1；已有账号不会自动删除）。
5. 客户端备注前缀。

连接域名同时用于客户端 SNI、服务端 `serverNames` 和本机 Nginx 证书，不再要求输入第三方 REALITY 目标站点。

## 7. 安装内容和文件位置

| 内容 | 路径 / 名称 |
|---|---|
| Xray 二进制 | `/usr/local/bin/xray` |
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| GeoIP / GeoSite | `/usr/local/share/xray/geoip.dat`、`geosite.dat` |
| 私钥、UUID、shortId | `/root/vless-reality/state.json` |
| 分享链接、PNG 二维码和 README.txt | `/root/vless-reality/share/` |
| 配置与更新备份 | `/root/vless-reality/backups/` |
| Nginx 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| Nginx HTTP-01 配置 | `/etc/nginx/conf.d/vless-reality-acme-http.conf` |
| 回落网站目录 | `/var/www/vless-reality/` |
| 证书部署目录 | `/etc/nginx/ssl/vless-reality/<域名>/` |
| acme.sh | `/root/.acme.sh/` |
| 防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙服务 | `vless-reality-firewall.service` |
| Xray 自动更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| Xray 自动更新服务 | `vless-reality-xray-update.service` |
| Xray 自动更新 timer | `vless-reality-xray-update.timer` |

### 分享链接和二维码

每个客户端地址族会生成一个 `.txt` 分享链接和一个 `.png` 二维码；`README.txt` 仅保存说明和链接，不会生成二维码。PNG 使用 `qrencode -s 10 -m 4 -l M`，采用较大的模块像素尺寸、四模块静区和中等级别纠错，便于保存后放大扫描。

安装完成时也会在 SSH 终端显示二维码，使用 `qrencode` 的 `ANSIUTF8` 字符输出。不同 SSH 终端、字体和自动换行可能影响二维码宽高比例，因此终端二维码仅作快速查看；正式扫描时优先使用 `/root/vless-reality/share/` 中对应的 PNG 文件。

`state.json`、Xray 配置、证书私钥、acme.sh 配置和分享目录包含敏感信息。**不要上传到公开 GitHub，也不要公开分享。**

首次运行会创建简单的默认网站首页；重跑时不会覆盖自定义 `index.html`。可将自己的静态网站文件放入 `/var/www/vless-reality/`。

## 8. 自动更新与回滚

- systemd timer：每周日服务器本地时间 04:20 触发，随机延迟最多 30 分钟。
- 更新前备份 Xray 二进制、配置和 GeoIP / GeoSite 文件。
- 使用 XTLS 官方安装器更新 Xray-core，再使用 `update-geodata` 更新地理数据库。
- 更新后检查版本、数据库文件并执行 `xray run -test`，通过后才重启服务。
- 更新或重启失败时恢复之前的 Xray 二进制、配置和 Geo 数据，并尝试重启旧版本。
- 安装和每周更新前都会创建备份，保存在 `/root/vless-reality/backups/`。当前脚本不会自动删除历史备份；请定期检查磁盘空间，确认不再需要后再手动清理旧备份。
- 自动更新会重启整个 Xray 服务；同一 Xray 进程承载的其他协议/入站也可能短暂中断。脚本不会主动修改其他协议配置。

## 9. 常用管理命令

```bash
# Xray 状态和日志
systemctl status xray --no-pager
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

# 专属防火墙链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN
```

检查公网监听时，Nginx 的 8443 不应显示公网地址，只应看到 `127.0.0.1:8443`。

## 10. 安全边界和限制

- 本脚本不是完整主机防火墙方案，不关闭其他端口，不修改 INPUT 默认策略。
- 不修改云安全组、SSH 端口或 sshd 配置。
- TCP 80 用于 HTTP-01；TCP 8443 只监听 loopback；UDP 443 完全不处理。
- 默认出站为 Xray `freedom`（VPS 直连）。如果原配置已有 outbounds / routing，脚本保留它们，实际出站依原配置决定。
- 中国大陆拦截只针对本项目的 VLESS 入站，不会过滤 VPS 系统进程或其他 Xray 入站。
- 若现有 Xray 配置使用 `routing.script`，脚本拒绝自动合并中国大陆路由规则。
- REALITY、自有网站和证书不能保证 VPS IP 永不被干扰或封锁；脚本不承诺免封或永久可用。
- 如果 TCP 443、TCP 80 或本机 TCP 8443 被非本项目服务占用，脚本会停止，不会杀进程。
- 对旧版配置迁移采取保守策略：如果发现旧版同 tag 入站但没有本脚本 `state.json`，脚本停止，避免重置原密钥和 UUID。

## 11. 项目范围之外

本项目不负责：

- 安装或配置 HY2、UDP 443、UDP 端口跳跃。
- 安装住宅 SOCKS5、静态住宅 IP 或代理落地服务。
- 配置 Xray SOCKS5 上游出站或链式代理。
- 配置 Cloudflare API Token、自动修改 DNS 或 Cloudflare 代理状态。
- 修改 SSH 端口、sshd 配置或云厂商安全组。
- 对 VPS 上所有程序实施系统级中国大陆出站封锁。

## 12. 官方项目和文档

- Xray-core：<https://github.com/XTLS/Xray-core>
- Xray-install：<https://github.com/XTLS/Xray-install>
- Xray REALITY 配置文档：<https://xtls.github.io/config/transports/reality.html>
- Xray Geo 数据文档：<https://xtls.github.io/config/geodata.html>
- XTLS Xray-rules-dat：<https://github.com/XTLS/Xray-rules-dat>
