# VLESS + Vision + REALITY 自动安装脚本

适用系统：Debian / Ubuntu（systemd）。脚本安装 Xray、Nginx、Let's Encrypt 证书，并创建 VLESS + Vision + REALITY 入站、客户端分享链接和二维码。

本版本在原功能上落实两项调整：

1. 为本脚本管理的 VLESS 入站增加专用 `freedom` 出站，并固定目标域名解析的地址族（IPv4 或 IPv6）。
2. 防火墙规则按所选监听模式启用 IPv4、IPv6 或双栈，并保留必要的 ICMPv6 控制报文。

SSH 白名单、自定义网站内容回落、HY2 备用模块不包含在本版本中。

## 1. 安装前准备

- 一台 Debian / Ubuntu、使用 systemd 的 VPS，并具有你选择的公网 IPv4 和/或 IPv6。
- 一个由你控制的域名。Cloudflare 使用 DNS only（灰云），不要开启橙云代理。
- DNS 记录必须直接指向 VPS：IPv4 模式要求只有正确的 A 记录；IPv6 模式要求只有正确的 AAAA 记录；双栈模式要求 A 和 AAAA 分别指向 VPS 对应地址。
- 确认 TCP 80、TCP 443、当前 SSH TCP 端口没有被无关程序占用。
- 云厂商安全组/上游防火墙必须放行所选地址族的 TCP 80、TCP 443 和 SSH 端口。请特别确认当前 SSH 会话使用的地址族在本次选择中被包含，避免因其他既有防火墙策略而失去远程连接。

脚本会安装系统软件包，并从 XTLS/Xray 官方安装脚本及 acme.sh 项目获取安装程序。执行前请自行审阅来源和内容。

## 2. 运行

以 root 身份执行：

```bash
curl -fL --retry 3 \
  "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" \
  -o /root/vless-reality-auto-install.sh

chmod 700 /root/vless-reality-auto-install.sh
bash /root/vless-reality-auto-install.sh
```

仓库当前 `main` 分支的脚本文件位于仓库根目录，文件名为 `vless-reality-auto-install.sh`。也可以先通过其他方式将脚本上传到 VPS，再执行：

```bash
bash /root/vless-reality-auto-install.sh
```

## 3. 监听模式与固定出站模式

安装时先选择 Xray TCP 443 入站监听方式：

| 选择 | 入站监听 | 防火墙受管规则 | 专用 VLESS 出站 |
|---|---|---|---|
| 1：IPv4 | IPv4 | 仅 IPv4 | 固定 IPv4（`ForceIPv4`） |
| 2：IPv6 | IPv6-only | 仅 IPv6 | 固定 IPv6（`ForceIPv6`） |
| 3：双栈 | IPv4 + IPv6 | IPv4 和 IPv6 | 安装时再选固定 IPv4 或 IPv6 |

双栈模式的第二个选择默认是 IPv4。你可以选择 IPv6；脚本不会把双栈入站误当成双栈出站，也不会让 VLESS 流量在 IPv4/IPv6 之间自动择优切换。

### 固定出站的实现方式

脚本创建独立 outbound：

- tag：`vless-reality-fixed-egress`
- protocol：`freedom`
- IPv4 策略：`streamSettings.sockopt.domainStrategy = ForceIPv4`
- IPv6 策略：`streamSettings.sockopt.domainStrategy = ForceIPv6`

路由只匹配本项目管理的 VLESS inbound：

1. `geosite:cn` 仍走 `block-cn`。
2. `geoip:cn` 仍走 `block-cn`。
3. 其余命中该 VLESS inbound 的流量走 `vless-reality-fixed-egress`。

其他 inbound 不会命中这三条专用路由，其他 outbound 和现有无关路由规则会保留。由于第三条是该 VLESS inbound 的兜底规则，原配置中排在它后面的、同样针对这个 VLESS inbound 的自定义路由规则不会再接管该入站流量；这是为了保证该入站的非中国流量始终使用指定地址族。其他入站的规则仍按原配置工作。

**固定地址族的边界：** `ForceIPv4` / `ForceIPv6` 控制 Freedom 出站对目标域名的解析地址族，并不把 IP 字面地址转换成另一种地址。如果目标域名没有所选地址族的记录，连接会失败，不会回退到另一地址族。若请求目标本身是 IPv4 字面地址，而出站固定 IPv6（或反过来），该请求也无法通过此固定出站。该设置本身也不负责在多网卡、多 IPv4 地址或策略路由环境中指定某个具体源 IP。

参考 Xray 官方说明：

- [Sockopt：domainStrategy、ForceIPv4 / ForceIPv6](https://xtls.github.io/en/config/transports/sockopt.html)
- [Outbound：tag 唯一性及 Freedom 的域名解析策略](https://xtls.github.io/en/config/outbound.html)

## 4. 防火墙行为

脚本为选中的地址族创建/更新 `VLESS_REALITY_IN` 链，并将受管跳转放在对应 `INPUT` 链前部。

- 放行 SSH TCP 端口（安装时确认）、TCP 80、TCP 443。
- 不添加 UDP 443 放行规则，也不主动修改现有 UDP 443 规则。
- 保持此前的禁止 ICMP echo-request（ping 请求）行为。
- IPv6 规则额外明确放行必要的 ICMPv6：目的不可达、Packet Too Big、超时、参数问题、路由器请求/通告、邻居请求/通告；之后才处理 ICMPv6 echo-request。
- 从双栈重新安装为单栈时，会尝试移除另一地址族中带有本脚本旧版/新版标记的受管链；不会主动清理不属于本脚本的链。
- 如果发现同名链存在但没有本脚本管理标记，脚本会拒绝清空它。

**重要：这条受管链不是完整的默认拒绝防火墙。** 对未匹配的流量，它使用 `RETURN` 交回系统原有 INPUT 规则继续处理。因此，未选择的地址族不会由本脚本新增 TCP 端口放行规则，但如果 VPS 原有防火墙策略是默认 ACCEPT，或其他服务/防火墙已经开放端口，这些现状不会被本脚本自动封锁。请同时检查云厂商安全组和服务器原有防火墙策略。脚本检测到 UFW 正在运行或 firewalld 正在运行时会停止，避免多套规则管理器互相覆盖。

## 5. 保留与更新

脚本会尽量保留现有 Xray 配置中的无关 inbound、outbound 和 routing 规则；只替换本项目的 `vless-reality-v4-in` / `vless-reality-v6-in`，并管理保留 tag `vless-reality-fixed-egress` 与 `block-cn`。如检测到专用出站 tag 被其他格式的配置占用，脚本会拒绝覆盖。

安装前会在 `/root/vless-reality/backups/` 创建 Xray 相关备份。安装过程中若 Xray 更改后出现错误，脚本会尝试恢复 Xray 二进制、配置、状态文件、Geo 数据、分享文件及 Xray systemd 服务文件。Nginx、ACME、系统软件包和防火墙修改不属于这项 Xray 回滚范围。

脚本还会安装每周定时更新任务：每周日 04:20，随机延迟最多 30 分钟。更新器会备份 Xray 二进制和 Geo 数据，更新后进行版本、Geo 数据和配置测试；失败时尝试回滚。

## 6. 重要文件与服务

| 项目 | 路径 / 名称 |
|---|---|
| Xray 配置 | `/usr/local/etc/xray/config.json` |
| Xray 状态、密钥及客户端 UUID | `/root/vless-reality/state.json` |
| 分享链接和二维码 | `/root/vless-reality/share/` |
| 安装/更新备份 | `/root/vless-reality/backups/` |
| 防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙服务 | `vless-reality-firewall.service` |
| 自动更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| 自动更新定时器 | `vless-reality-xray-update.timer` |
| Nginx ACME HTTP 配置 | `/etc/nginx/conf.d/vless-reality-acme-http.conf` |
| Nginx 本机 TLS 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |

常用检查命令：

```bash
systemctl status xray --no-pager
systemctl status nginx --no-pager
systemctl status vless-reality-firewall --no-pager
systemctl list-timers vless-reality-xray-update.timer
xray run -test -config /usr/local/etc/xray/config.json
journalctl -u xray -n 100 --no-pager
```

## 7. 注意事项

- 不要把 `/root/vless-reality/state.json`、REALITY 私钥或客户端分享链接公开上传。分享链接和二维码相当于客户端凭据。
- Cloudflare 必须保持 DNS only；证书申请和域名解析检查要求域名直接解析到 VPS。
- IPv4/IPv6 模式选择会同时影响 Xray 入站监听、Nginx ACME HTTP 监听及本脚本生成的防火墙规则。更换模式时请同步调整 A/AAAA 记录及云安全组。
- IPv6-only VPS 必须具备可用的 IPv6 默认路由和上游连通性。仅有 IPv6 地址但没有可用路由，不能正常提供服务。
- 脚本会把系统级 DNS 解析结果用于验证 A/AAAA 记录；DNS 缓存、递归解析器或记录尚未传播可能导致验证失败。
- 当前回落站点只是脚本生成的默认静态 Welcome 页面。自定义真实网站内容回落不属于本版本范围。
- 当前未增加 HY2 模块，也不会主动调整 UDP 443。

## 8. 本版本验证范围

交付前进行了以下静态/模拟检查：

- 主安装脚本、生成的防火墙子脚本和自动更新子脚本均通过 `bash -n` 语法检查。
- 脚本内嵌的 14 个 Python heredoc 全部通过语法解析。
- 使用模拟 Xray 配置验证：专用 Freedom outbound 会生成正确 `ForceIPv4` / `ForceIPv6` 策略；VLESS 受管路由按“国内拦截在前、固定出站兜底在后”的顺序生成；切换出站地址族时保留模拟配置中的无关 outbound 和无关 routing 规则。
- 使用模拟的 `iptables` / `ip6tables` 命令验证 IPv4、IPv6、双栈三个模式的规则调用范围；该测试不是实际内核防火墙测试。

**没有在真实 VPS 上执行安装、签发证书、启动服务或验证公网连通性。** 部署前仍应先做好 VPS 快照/备份，并确认云安全组规则。建议先在测试 VPS 上完整安装验证，再用于正式服务器。
