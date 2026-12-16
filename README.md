# VLESS + Vision + REALITY（自有域名 / 自建回落网站）

在 Debian / Ubuntu VPS 上交互式部署 Xray 的 VLESS + XTLS Vision + REALITY。REALITY 的 `target` 指向 VPS 本机 Nginx（`127.0.0.1:8443`），Nginx 使用用户自己的 Cloudflare 二级域名和 Let's Encrypt ECDSA P-384 证书。

> **重要：** 本项目的中国大陆目的地址拦截由 Xray 路由规则实现，只针对本项目管理的 VLESS 入站流量；脚本中的 iptables 规则用于入站端口放行和屏蔽 ICMP echo-request，不是全 VPS 的中国 IP 出站防火墙。

## 功能概览

| 项目 | 实现方式 | 说明 |
|---|---|---|
| 协议组合 | VLESS + `xtls-rprx-vision` + REALITY | Xray 服务端 |
| 传输 | TCP / RAW | 客户端分享链接使用 `type=tcp` |
| 入口 | TCP 443 | 不配置 UDP 443 |
| REALITY target | `127.0.0.1:8443` | VPS 本机 Nginx，不使用第三方热门网站 |
| SNI / serverNames | 用户交互输入的自有 CF 二级域名 | 客户端链接也使用该域名作为 SNI |
| DNS | CF DNS only（灰云） | 脚本解析 A / AAAA，并要求结果与本机所选公网 IP 一致；不会调用 Cloudflare API |
| 网站 TLS 证书 | Let's Encrypt ECDSA P-384 | acme.sh + HTTP-01，需公网 TCP 80 可达 |
| Xray 安装 | XTLS 官方安装器 | 安装最新正式版，并检查版本不低于脚本设置的最低版本 |
| Xray 自动更新 | systemd timer | 每周日 04:20，随机延迟最多 30 分钟；同时更新 GeoIP / GeoSite 数据 |
| 客户端最低版本 | REALITY `minClientVer` | 默认 `26.3.27`；保留 state 和受管入站中更高的版本 |
| 中国大陆目的地址拦截 | `geosite:cn` + `geoip:cn` → `block-cn` | 只匹配本项目受管 VLESS inbound tag |
| 地址族 | IPv4 / IPv6 / 双栈交互选择 | 需要对应公网地址及 DNS 记录 |
| 多客户端 | 1–100 个 UUID | 已有客户端会保留；脚本不会因输入较小数量而自动删除已有账号 |
| 分享 | VLESS URI + PNG 二维码 | 每个账号按所选 IP 地址族生成分享文件 |
| 备份 | 安装前备份 Xray 文件 | 保存二进制、配置、Geo 数据、state、分享资料及 Xray systemd 文件 |

## 工作结构

```text
客户端
  |
  | VLESS + Vision + REALITY / TCP 443
  | 连接地址：VPS 公网 IPv4 或 IPv6
  | SNI：用户自己的 CF 二级域名
  v
Xray :443
  |
  | REALITY target = 127.0.0.1:8443
  v
Nginx 127.0.0.1:8443
  |
  | Let's Encrypt ECDSA P-384 证书
  | 自有域名网站内容
  v
本机网站根目录
```

Xray 对本项目受管 VLESS inbound 的路由：

```text
VLESS inbound
   |
   +-- geosite:cn --> block-cn（blackhole）
   |
   +-- geoip:cn   --> block-cn（blackhole）
   |
   +-- 其他目的地 --> 继续使用现有默认出站/其他路由规则
```

## 环境要求

- Debian 或 Ubuntu，使用 systemd。
- root 权限。
- VPS 至少有一个可从公网访问的全局 IPv4 或 IPv6 地址。
- 已在 Cloudflare 添加自己的二级域名记录，并设置为 **DNS only（灰云）**。
- 所选地址族的 DNS 记录必须直接解析到本机 VPS：
  - IPv4 模式：A 记录只解析到本机 IPv4，不能残留 AAAA 记录。
  - IPv6 模式：AAAA 记录只解析到本机 IPv6，不能残留 A 记录。
  - 双栈模式：A 和 AAAA 分别只解析到本机 IPv4、IPv6。
- 公网 TCP 80、TCP 443 和实际 SSH 端口需要在云厂商安全组中放行。
- TCP 8443 仅由 Nginx 绑定 `127.0.0.1`，不需要在公网安全组开放。
- Nginx 版本需要支持配置中使用的 `ssl_reject_handshake` 指令（Nginx 1.19.4 或更新版本）。
- 如果 UFW 正在运行或 firewalld 服务处于 active，安装脚本会停止并要求先明确防火墙管理方式，避免混用规则。

## Cloudflare DNS 配置

在 Cloudflare DNS 中创建记录：

| 记录类型 | 名称 | 内容 | 代理状态 |
|---|---|---|---|
| A | 你的二级域名 | VPS 公网 IPv4 | DNS only（灰云） |
| AAAA | 你的二级域名 | VPS 公网 IPv6（仅 IPv6 或双栈时） | DNS only（灰云） |

脚本会使用系统 DNS 解析结果，与安装时检测并确认的 VPS 公网 IP 比对。若解析地址不一致、额外存在其他 A/AAAA 记录，或选择的地址族与记录不匹配，安装会停止。

脚本不会登录 Cloudflare，也不会替用户修改 DNS 记录或代理状态。DNS 解析结果匹配是对灰云设置的间接检查，不是通过 Cloudflare API 读取控制面板中的代理开关。

## 安装

在交互式终端执行。建议先下载脚本、检查内容，再运行：

```bash
curl -fL \
  https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh \
  -o vless-reality-auto-install.sh

chmod 700 vless-reality-auto-install.sh
bash -n vless-reality-auto-install.sh
sudo bash vless-reality-auto-install.sh
```

脚本会交互询问：

1. 选择 IPv4、IPv6 或双栈。
2. 确认 VPS 公网 IP。
3. 输入自己的 Cloudflare 二级域名 / REALITY SNI。
4. 输入证书通知邮箱（可留空）。
5. 确认 SSH TCP 端口。脚本不会修改 sshd 配置。
6. 输入客户端 UUID 总数（1–100）及备注前缀。

安装前会检查 DNS、端口占用和配置冲突。请保持当前 SSH 会话，不要在尚未验证新连接前关闭现有管理会话。

## 端口与防火墙行为

| 端口 / 协议 | 用途 | 脚本行为 |
|---|---|---|
| TCP 80 | Let's Encrypt HTTP-01 验证 | Nginx 监听；防火墙链中放行 |
| TCP 443 | VLESS + Vision + REALITY | Xray 监听；防火墙链中放行 |
| TCP 8443 | Nginx REALITY 回落站点 | 只监听 `127.0.0.1`，不对公网监听 |
| TCP SSH 端口 | SSH 管理 | 交互确认实际端口；防火墙链中放行；不修改 sshd |
| UDP 443 | 不使用 | 不检查、不开放、不关闭、不修改 |
| ICMP echo-request | Ping | IPv4 / IPv6 规则中丢弃 echo-request |

防火墙脚本建立独立的 `VLESS_REALITY_IN` 链，并将跳转追加到 INPUT 链。该自定义链显式 ACCEPT 上表列出的 TCP 端口，对其他数据包 RETURN，由现有 INPUT 后续规则及默认策略继续处理。它不会把 INPUT 默认策略改为 DROP，也不会替代云厂商安全组。

如果现有 INPUT 链在本项目跳转规则之前已经有匹配的 DROP 规则，相关端口仍可能被前置规则拦截。安装后应检查实际 iptables / ip6tables 规则和云安全组。

## 中国大陆目的地址拦截：作用范围

本项目通过 Xray 路由实现：

- `geosite:cn`：匹配 Xray 可识别的中国大陆域名。
- `geoip:cn`：匹配 Xray GeoIP 数据库中的中国大陆 IPv4 / IPv6 地址。
- 两类规则的 outbound 均为 `block-cn`（blackhole）。
- 规则绑定本项目当前启用的 VLESS inbound tag，不会把 VPS 上所有进程的出站流量一并封锁。
- `routing.domainStrategy` 设置为 `IPOnDemand`，以便 IP 规则在需要时解析域名目的地址。
- 入站启用 HTTP、TLS、QUIC sniffing，帮助 Xray 识别域名信息。

**这不是“整个 VPS 不允许访问中国大陆”的系统级防火墙。** VPS 上的 apt、acme.sh、Nginx、SSH 或其他程序不受这两条 VLESS 入站路由规则限制。脚本没有使用中国 IP ipset，也没有在系统 OUTPUT 链中屏蔽中国 IP。

GeoIP / GeoSite 数据由 Xray 官方安装器的 `update-geodata` 动作更新。该动作更新 GeoIP Full 和 GeoSite Expanded 数据；Xray 内置的基础数据与扩展数据不同。参见 [XTLS/Xray-install 官方说明](https://github.com/XTLS/Xray-install)。

地理 IP 数据库存在归属误差，域名分类也依赖数据版本及流量能否被识别；不能将地理规则理解为百分之百准确的物理地理位置判定。

## Xray 版本与自动更新

脚本通过 XTLS 官方安装器执行正式版安装 / 更新，而不是把 Xray 固定在某个版本号。脚本中的 `XRAY_MIN_VERSION=26.9.8` 是最低允许版本门槛，不是指定安装版本；安装器会获取执行时最新的正式版。

每周更新由以下 systemd 单元管理：

- `vless-reality-xray-update.timer`
- `vless-reality-xray-update.service`
- 更新脚本：`/usr/local/sbin/vless-reality-xray-update`

计划时间为每周日 04:20，带最多 30 分钟随机延迟，并启用 `Persistent=true`。更新流程会备份 Xray 二进制、配置和 Geo 数据；下载官方安装器，更新 Xray 与 Geo 数据，进行最低版本检查、配置测试及服务状态检查。若受检查的步骤失败，更新脚本会尝试恢复备份。

自动更新不是绝对无风险的事务回滚。云网络故障、磁盘损坏、第三方服务单元被外部修改、系统依赖变化等情况仍可能需要人工检查。升级前仍建议保留 VPS 快照或外部备份。

## REALITY 客户端最低版本限制

受管入站的最低客户端版本基线为：

```json
"minClientVer": "26.3.27"
```

脚本会把以下版本进行比较，并使用较高者：

- 项目设定的基线 `26.3.27`；
- `state.json` 中已保存的 `minClientVer`；
- 当前项目受管 REALITY inbound 中已设置的 `minClientVer`。

因此重复部署不会主动降低已经保存的更高限制。该字段表示 REALITY 握手中客户端报告的 Xray 版本门槛，不等同于手机应用的市场版本号。

**兼容性提醒：** 部分第三方客户端并不按 Xray-core 的同一版本格式报告 REALITY 客户端版本。例如部分 Mihomo 版本曾报告 `1.8.2`；在服务端要求 `26.3.27` 时，这类客户端会被版本门槛拒绝。请先用实际客户端验证 REALITY 握手和服务端日志。不要为了让某个客户端连接而随意降低门槛；如果需要兼容旧内核，应先明确兼容性和安全取舍。

官方 REALITY 配置说明：[`minClientVer` 是可选的最低 Xray 客户端版本，格式为 `x.y.z`](https://xtls.github.io/config/transports/reality.html)。

## 客户端链接、二维码和状态文件

安装后生成的文件位于：

```text
/root/vless-reality/
├── state.json          # REALITY 私钥、公钥、Short ID、客户端 UUID、minClientVer
├── ssh-port            # 确认过的 SSH TCP 端口
├── share/              # VLESS 分享链接及 PNG 二维码
└── backups/            # 安装和更新备份
```

权限采用 root 私有目录。`state.json` 含 REALITY 私钥和客户端身份信息，**绝不能上传到公开 GitHub 仓库、发给客户端或公开分享**。客户端只需要分享链接中的 UUID、Public Key、Short ID、SNI 等信息，不需要服务端 Private Key。

每个客户端会生成 `.txt` 分享链接及对应 `.png` 二维码。双栈模式会分别生成 IPv4 与 IPv6 连接地址；连接地址使用 VPS IP，SNI 使用用户自己的域名。

## 配置文件与服务

| 项目 | 路径 / 名称 |
|---|---|
| Xray 二进制 | `/usr/local/bin/xray` |
| Xray 主配置 | `/usr/local/etc/xray/config.json` |
| Xray Geo 数据 | `/usr/local/share/xray/` |
| Nginx 网站根目录 | `/var/www/vless-reality/` |
| Nginx HTTP-01 配置 | `/etc/nginx/conf.d/vless-reality-acme-http.conf` |
| Nginx TLS 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| Nginx 证书目录 | `/etc/nginx/ssl/vless-reality/` |
| Xray 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| 入站防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |

脚本会保留现有配置中的非本项目 inbound、outbound 和 routing rules，并只管理自己的 inbound tag 及 `block-cn` 相关规则；如果发现配置结构冲突或自定义 routing script，可能会停止而不是猜测如何合并。

对于旧版使用 `tag=vless-in` 的安装，或者曾经人工修改过受管 inbound / 密钥的服务器，不要直接把本脚本当作无损升级工具。先备份 `/usr/local/etc/xray/config.json` 和 `/root/vless-reality/`，确认旧版 UUID、REALITY 密钥和 Short ID 的迁移方案后再执行。

## 安装后检查

```bash
# Xray 和 Nginx 状态
systemctl status xray --no-pager
systemctl status nginx --no-pager

# Xray 配置测试
/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json

# 监听端口
ss -lntp | grep -E ':(80|443|8443|你的SSH端口)\b'

# 检查 REALITY 相关配置
jq '.inbounds[] | select(.tag | startswith("vless-reality-")) | {tag,listen,port,protocol,streamSettings,sniffing}' \
  /usr/local/etc/xray/config.json

# 检查中国大陆路由规则
jq '.routing | {domainStrategy, rules}' /usr/local/etc/xray/config.json

# 检查更新定时器
systemctl list-timers --all | grep vless-reality-xray-update

# 检查防火墙链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN
```

客户端连接失败时，先确认客户端 REALITY 版本兼容性，再检查服务端日志：

```bash
journalctl -u xray -n 200 --no-pager
```

## 注意事项

1. 本项目不会修改 Cloudflare DNS，不会自动把橙云切换为灰云。
2. 本项目不配置 HY2、SOCKS5、其他代理落地服务，也不配置 UDP 443。
3. TCP 8443 只用于本机 Nginx 回落，不应在公网开放。
4. 请在云安全组放行 TCP 80、TCP 443 和实际 SSH 端口。
5. 不要公开 `/root/vless-reality/state.json`、分享链接目录或任何 Private Key。
6. 安装前请为已有 VPS 制作快照；尤其不要在有旧 Xray 服务的生产机上未经迁移检查直接重装。

## 上游项目

- [Xray-core](https://github.com/XTLS/Xray-core)
- [XTLS/Xray-install](https://github.com/XTLS/Xray-install)
- [Project X REALITY 配置文档](https://xtls.github.io/config/transports/reality.html)
