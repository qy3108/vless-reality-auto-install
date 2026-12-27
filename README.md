# VLESS + Vision + REALITY 自动安装

面向 Debian / Ubuntu VPS 的 Xray 自动部署脚本，提供 VLESS + REALITY + XTLS Vision，使用 TCP 443 对外提供服务，并由本机 Nginx 处理 REALITY 回落请求。

项目设计重点是保持网络路径简单：不叠加额外代理层、不主动填充流量、不做随机分片，也不擅自修改系统 TCP 拥塞控制参数。优先考虑连接稳定性、延迟和实际吞吐，不把“伪装参数越多越好”当作设计原则。

> **重要：没有任何配置可以保证流量不可识别或 VPS IP 永不被封锁。** REALITY 提供特定的握手与回落机制，实际可用性仍受 IP/ASN 声誉、机房线路、目标域名、网络环境、流量行为和客户端实现影响。请勿将本项目理解为“免封”或“不可检测”方案。

## 设计概览

- 协议：VLESS + REALITY + `xtls-rprx-vision`。
- 传输：TCP / RAW，公网服务端口 TCP 443。
- 域名：每台 VPS 使用独立子域名作为连接地址和 REALITY SNI。
- DNS：Cloudflare DNS only（灰云），A / AAAA 记录指向对应 VPS 公网地址。
- 回落：Nginx TLS 回落仅监听 `127.0.0.1:8443`，不向公网开放 8443。
- 证书：acme.sh + Let's Encrypt HTTP-01，ECDSA P-384；不需要 Cloudflare API Token。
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

- 支持 Debian / Ubuntu 和 systemd。
- 自动检测公网 IPv4 / IPv6，可选择 IPv4、IPv6 或双栈监听。
- 双栈模式下可选择 Xray 出站固定使用 IPv4 或 IPv6。
- 交互确认当前 SSH TCP 端口；仅在项目专属防火墙链中放行，不修改 sshd。
- 检查域名 DNS 解析结果与 VPS 公网地址是否匹配。
- UFW 或 firewalld 正在运行时停止安装，避免同时由多套防火墙管理方式接管规则。

### Xray 与服务端

- 通过 XTLS 官方 Xray-install 安装 Xray-core；最低版本门槛为 `26.9.9`，安装器安装其当前提供的版本。
- 自动生成 REALITY X25519 密钥、Short ID 和 VLESS UUID。
- 支持创建 1–100 个客户端账号；已有客户端 UUID 会保留，不会自动删除。
- 使用 `xtls-rprx-vision`、RAW 传输和 Chrome TLS fingerprint。
- 新建受管 REALITY 入站显式设置 `minClientVer: "1.8.2"`。这是当前脚本采用的服务端兼容性门槛，不是客户端版本号，也不是抗审查强化参数。
- Xray 配置会保留非本项目管理的其他入站、出站和路由项目；同一 Xray 进程重启或更新时，其他业务仍可能短暂中断。

### 客户端文件导出

每个客户端会生成一套文件，统一保存在：

```text
/root/vless-reality/share/
├── README.txt
├── client-01.txt
├── client-01.png
├── client-01-xray.json
├── client-01-mihomo.yaml
└── client-01-details.txt
```

账号数量大于 1 时，会继续生成 `client-02-*`、`client-03-*` 等文件。每个账号独立使用自己的 UUID。

| 文件 | 用途 |
|---|---|
| `client-XX.txt` | 标准 `vless://` 分享链接，供支持 VLESS + REALITY + Vision 的客户端导入 |
| `client-XX.png` | 对应分享链接二维码 |
| `client-XX-xray.json` | 完整 Xray 客户端 JSON，包含本机 SOCKS5 和 HTTP 入站 |
| `client-XX-mihomo.yaml` | Mihomo 最小独立配置文件，包含节点、代理组和默认代理规则 |
| `client-XX-details.txt` | 中文参数清单、文件用途和兼容性说明 |
| `README.txt` | 当前服务器地址、SNI、客户端文件清单和注意事项 |

#### Shadowrocket（小火箭）与 V2RayN

小火箭、V2RayN 以及其他支持标准 VLESS 分享 URI 的客户端，优先使用 `client-XX.png` 扫码，或复制 `client-XX.txt` 中的 `vless://` 链接导入。分享链接中包含 UUID、端口、Flow、SNI、指纹、公钥和 Short ID。

不同客户端支持的 URI 扩展参数可能不同；客户端不识别某个可选扩展参数时，不代表基础 VLESS URI 的其他字段也无效。遇到连接失败应以客户端实际支持的 REALITY 握手能力为准。

#### Xray 客户端 JSON

`client-XX-xray.json` 是独立的 Xray 客户端配置，不是服务端配置。它默认在本机开放：

- SOCKS5：`127.0.0.1:10808`
- HTTP：`127.0.0.1:10809`

将文件放到安装了 Xray-core 的客户端设备，使用对应版本的 Xray-core 启动即可。配置内的 REALITY `password` 字段存放服务端公钥；当前 Xray 文档使用 `password` 作为客户端字段名称，旧名称为 `publicKey`。

#### Mihomo YAML 与版本限制

`client-XX-mihomo.yaml` 是一个最小独立配置，默认 mixed-port 为 `7890`，包含一个 VLESS 节点和一个 `PROXY` 选择组。可以作为独立配置导入；合并到已有 Mihomo 配置时，应将 `proxies` 下的节点条目放入现有 `proxies`，并将节点名称加入自己的代理组。

**重要兼容限制：** 当前 Mihomo 官方 REALITY 文档明确说明，不保证兼容 Xray-core `26.7.11` 及以上版本的 REALITY 服务端。本项目 Xray 最低版本为 `26.9.9`，因此导出的 Mihomo YAML 只能视为按 Mihomo 当前字段格式生成的配置模板，不能据此保证握手成功。服务端的 `minClientVer: "1.8.2"` 不能绕过这项兼容限制。请先用实际 Mihomo 版本测试；如果不能连接，不要继续盲目修改 UUID、SNI 或 Short ID。

分享 URI 和 Mihomo YAML 包含 `support-x25519mlkem768` 选项。它表示客户端密钥交换能力提示，不等于服务端和客户端组合已通过握手兼容测试。

参考：
- [Xray REALITY 客户端配置](https://xtls.github.io/config/transports/reality.html)
- [Mihomo REALITY 配置与兼容性说明](https://wiki.metacubex.one/en/config/proxies/tls/)
- [Mihomo 关于 Xray REALITY 兼容性的说明](https://github.com/MetaCubeX/mihomo/issues/3193)

### Nginx 与证书

- 安装 Nginx，并配置 HTTP-01 Webroot。
- 直接下载 acmesh-official/acme.sh 官方主程序，优先使用 `raw.githubusercontent.com`，失败时尝试 jsDelivr 镜像。
- 下载后检查文件大小、shebang、版本字段，并执行 `sh -n` 语法检查；不把未经校验的下载内容通过 shell 管道执行。
- 本项目只使用 HTTP-01 Webroot，因此仅安装 acme.sh 核心脚本并创建空的可选插件目录；不使用 DNS API 插件。
- 安装到 `/root/.acme.sh/`，保留 acme.sh 自带的每日证书续期 cron。
- 申请 ECDSA P-384 证书并部署到 Nginx 回落使用的证书目录。
- 公网 TCP 80 用于 HTTP-01 证书签发和续期；公网 TCP 443 由 Xray 使用。
- 回落网页仅用于本机 TLS 回落响应，不应视为隐藏 IP 或防止封锁的保证。

### 防火墙与系统影响

- 使用项目专属 iptables / ip6tables 链管理所需 INPUT 规则。
- 放行安装时确认的 SSH TCP 端口、TCP 80 和 TCP 443。
- 不修改 INPUT 默认策略，不清空其他防火墙链，不主动关闭其他服务端口。
- 不添加、不删除、不限制 UDP 443 规则；HY2 等 UDP 服务不由本项目管理。
- 不修改云厂商安全组。云安全组仍需自行放行所需 TCP 端口。
- 不修改 SSH 端口或 sshd 配置。
- 不自动启用 BBR，不写入 sysctl 配置，不修改系统 TCP congestion control 或 qdisc。

### Xray 路由与出站

- 针对本项目管理的 VLESS 入站，添加 `geosite:cn` 和 `geoip:cn` 拦截规则。
- 其余本项目 VLESS 流量通过专属 freedom 出站，并按安装时选择的地址族固定使用 IPv4 或 IPv6。
- 不会因此改变 VPS 其他 Xray 入站业务的出站策略；但更新或重启 Xray 进程可能影响同一进程承载的其他业务。

### 自动更新与备份

- 安装每周日 04:20 运行的 Xray 更新 timer，并加入最多 30 分钟随机延迟。
- 更新 Xray-core 和 Geo 数据前创建备份。
- 更新后检查 Xray 版本、Geo 数据文件和配置；失败时尝试恢复旧 Xray 二进制与数据。
- 更新会重启 Xray 服务；同一 Xray 进程承载的其他入站或协议也可能短暂中断。
- 备份位于 `/root/vless-reality/backups/`。请预留磁盘空间并定期检查备份占用。

## 环境要求

- Debian 或 Ubuntu，使用 systemd。
- root 权限。
- VPS 至少有一种可用公网地址：IPv4 或 IPv6。
- 已在 Cloudflare DNS 创建本机子域名，记录设为 DNS only（灰云）。
- 云厂商安全组 / 云防火墙按实际监听地址族放行：
  - SSH TCP 端口（安装时确认）
  - TCP 80（Let's Encrypt HTTP-01）
  - TCP 443（VLESS + REALITY）

## 安装

以 root 身份执行。推荐通过 GitHub API 获取主分支文件，避免 VPS 到 `raw.githubusercontent.com` 的线路返回 HTTP 503 时无法下载。下载完成后会使用 Git Blob SHA-1 校验文件，再进行 Bash 语法检查：

```bash
apt-get update
apt-get install -y curl ca-certificates python3

set -euo pipefail
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

API_URL="https://api.github.com/repos/qy3108/vless-reality-auto-install/contents/vless-reality-auto-install.sh?ref=main"

curl -fLsS --retry 5 --retry-all-errors --retry-delay 3 \\
  --connect-timeout 10 --max-time 180 \\
  -H "Accept: application/vnd.github+json" \\
  -H "Cache-Control: no-cache" \\
  "$API_URL" -o "$TMP_DIR/script.json"

python3 - "$TMP_DIR/script.json" "$TMP_DIR/vless-reality-auto-install.sh" <<'PY'
import base64, hashlib, json, sys

source, destination = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    obj = json.load(f)

if obj.get("encoding") != "base64" or not obj.get("content"):
    raise SystemExit("GitHub API 没有返回可用的 base64 文件内容")

data = base64.b64decode("".join(obj["content"].split()), validate=True)
actual = hashlib.sha1(
    b"blob " + str(len(data)).encode("ascii") + b"\\0" + data
).hexdigest()

if actual != obj.get("sha"):
    raise SystemExit("Git Blob SHA-1 校验失败，拒绝执行")

if b"--export-clients" not in data:
    raise SystemExit("下载文件缺少客户端导出功能，拒绝执行")

with open(destination, "wb") as f:
    f.write(data)

print("GitHub 文件校验通过：", actual)
PY

bash -n "$TMP_DIR/vless-reality-auto-install.sh"
install -m 700 "$TMP_DIR/vless-reality-auto-install.sh" /root/vless-reality-auto-install.sh

bash /root/vless-reality-auto-install.sh
```

如果 API 下载也失败，可再尝试 GitHub 网页文件地址或 jsDelivr 镜像；不要把 503 的错误页当成脚本执行。

安装过程会交互确认 SSH TCP 端口、监听地址族、VPS 公网地址、Cloudflare 子域名、证书通知邮箱、双栈出站地址族以及客户端账号数量和备注前缀。

## 在已安装的 VPS 上单独重新生成客户端文件

如果服务端已经搭建完成，只是旧版本目录里只有 `.txt` 和 `.png`，不需要重新安装、不需要重启 Xray。使用最新脚本的导出模式：

```bash
curl -fL -H 'Cache-Control: no-cache' "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh" -o /root/vless-reality-auto-install.sh
grep -q -- '--export-clients' /root/vless-reality-auto-install.sh || { echo '下载到的脚本不含导出功能，请重新下载或检查缓存。'; exit 1; }
bash /root/vless-reality-auto-install.sh --export-clients
```

该模式仅读取：

- `/root/vless-reality/state.json`
- `/usr/local/etc/xray/config.json`

并在 `/root/vless-reality/share/` 重新生成客户端链接、二维码、Xray JSON、Mihomo YAML 和中文参数说明。它不会申请证书、修改防火墙、安装/更新 Xray 或重启服务。需要系统已有 `python3` 和 `qrencode`。

查看导出结果：

```bash
ls -lah /root/vless-reality/share/
cat /root/vless-reality/share/README.txt
cat /root/vless-reality/share/client-01-details.txt
```

## 安装后主要文件

| 内容 | 路径 / 名称 |
|---|---|
| Xray 服务端配置 | `/usr/local/etc/xray/config.json` |
| REALITY 私钥、客户端 UUID 和状态 | `/root/vless-reality/state.json` |
| 客户端分享与完整导出文件 | `/root/vless-reality/share/` |
| 备份目录 | `/root/vless-reality/backups/` |
| 防火墙脚本 | `/usr/local/sbin/vless-reality-firewall` |
| 防火墙服务 | `vless-reality-firewall.service` |
| 更新脚本 | `/usr/local/sbin/vless-reality-xray-update` |
| 更新服务 | `vless-reality-xray-update.service` |
| 更新定时器 | `vless-reality-xray-update.timer` |
| Nginx 网站目录 | `/var/www/vless-reality/` |
| Nginx 回落配置 | `/etc/nginx/conf.d/vless-reality-fallback.conf` |
| ACME 证书目录 | `/root/.acme.sh/` |

`state.json` 和 Xray 服务端配置包含 REALITY 私钥等高度敏感信息。客户端导出文件包含 UUID 和节点连接资料。不要将这些文件上传到公开仓库或发送给不可信的人。客户端文件默认设置为仅 root 可读写（权限 `0600`）。

## 常用检查命令

```bash
# Xray 服务状态
systemctl status xray --no-pager

# Xray 日志
journalctl -u xray -n 100 --no-pager

# 检查 Xray 服务端配置
/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json

# 查看 TCP 443 监听
ss -lntp | grep ':443'

# 检查 Nginx 配置
nginx -t
systemctl status nginx --no-pager

# 查看自动更新定时器
systemctl list-timers vless-reality-xray-update.timer

# 查看项目防火墙链
iptables -S VLESS_REALITY_IN
ip6tables -S VLESS_REALITY_IN

# 单独重新生成客户端导出文件
bash <(curl -fsSL "https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main/vless-reality-auto-install.sh") --export-clients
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
- [Mihomo REALITY 配置文档](https://wiki.metacubex.one/en/config/proxies/tls/)
