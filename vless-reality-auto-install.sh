
#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# VLESS + Vision + REALITY 一键安装脚本
#
# 1. TCP 443
# 2. REALITY target: 127.0.0.1:8443 本机 Nginx
# 3. 自有 CF 二级域名作为 SNI
# 4. Let's Encrypt ECDSA 证书
# 5. 最新版 Xray + 每周自动更新及回滚
# 6. 不降低原有 minClientVer
# 7. Xray geosite/geoip 回国路由屏蔽
# 8. iptables + ip6tables + ipset 系统级屏蔽
# 9. 中国 IPv4/IPv6 IP 列表定期更新
#
# 不修改 SSH 端口
# 不主动开放 UDP 443
# 不设置防火墙默认策略
# ============================================================

DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
SSH_PORT="${SSH_PORT:-22}"
SERVER_IP="${SERVER_IP:-}"

MIN_CLIENT_VER_DEFAULT="${MIN_CLIENT_VER:-26.3.27}"

XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
XRAY_DAT_DIR="/usr/local/share/xray"

NGINX_CONF="/etc/nginx/conf.d/vless-reality.conf"
NGINX_HTTP_CONF="/etc/nginx/conf.d/vless-reality-http.conf"

STATE_DIR="/etc/vless-reality"
CLIENT_INFO="/root/vless-reality-client.txt"

REALITY_TARGET="127.0.0.1:8443"

CN_IPV4_URL="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china.txt"
CN_IPV6_URL="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt"

IPV4_LIST="${STATE_DIR}/china_ipv4.txt"
IPV6_LIST="${STATE_DIR}/china_ipv6.txt"

log() {
    echo -e "\033[1;32m[INFO]\033[0m $*"
}

warn() {
    echo -e "\033[1;33m[WARN]\033[0m $*"
}

err() {
    echo -e "\033[1;31m[ERR ]\033[0m $*" >&2
}

die() {
    err "$*"
    exit 1
}

# ------------------------------------------------------------
# 1. Root 检查及交互输入
# ------------------------------------------------------------

[[ "$EUID" -eq 0 ]] || die "请使用 root 运行"

if [[ -z "$DOMAIN" ]]; then
    read -rp "请输入你的 CF 二级域名（灰云 A 记录指向 VPS IP）: " DOMAIN
fi

if [[ -z "$EMAIL" ]]; then
    read -rp "请输入 Let's Encrypt 邮箱: " EMAIL
fi

[[ -n "$DOMAIN" && -n "$EMAIL" ]] || die "DOMAIN 和 EMAIL 不能为空"

DOMAIN="${DOMAIN,,}"

if [[ ! "$DOMAIN" =~ ^([a-z0-9-]+\.)+[a-z]{2,}$ ]]; then
    die "域名格式不正确"
fi

if [[ -z "$SERVER_IP" ]]; then
    SERVER_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org 2>/dev/null || true)"
fi

log "域名：$DOMAIN"
log "邮箱：$EMAIL"
log "SSH 端口：$SSH_PORT"
log "VPS 公网 IP：${SERVER_IP:-未获取}"
log "REALITY target：$REALITY_TARGET"

# 必须在交互输入 DOMAIN 后设置目录
WEBROOT="/var/www/${DOMAIN}"
CERT_DIR="/etc/nginx/ssl/${DOMAIN}"

# ------------------------------------------------------------
# 2. 安装系统依赖
# ------------------------------------------------------------

log "安装系统依赖..."

if command -v apt-get >/dev/null 2>&1; then

    export DEBIAN_FRONTEND=noninteractive

    apt-get update

    apt-get install -y \
        curl \
        jq \
        openssl \
        nginx \
        ipset \
        iptables \
        iproute2 \
        uuid-runtime \
        ca-certificates \
        socat \
        cron \
        dnsutils \
        util-linux

elif command -v dnf >/dev/null 2>&1; then

    dnf install -y \
        curl \
        jq \
        openssl \
        nginx \
        ipset \
        iptables \
        iproute \
        util-linux \
        ca-certificates \
        socat \
        cronie \
        bind-utils

    systemctl enable --now crond

elif command -v yum >/dev/null 2>&1; then

    yum install -y \
        curl \
        jq \
        openssl \
        nginx \
        ipset \
        iptables \
        iproute \
        util-linux \
        ca-certificates \
        socat \
        cronie \
        bind-utils

    systemctl enable --now crond

else
    die "未识别的包管理器"
fi

command -v iptables >/dev/null || die "缺少 iptables"
command -v ip6tables >/dev/null || die "缺少 ip6tables"
command -v ipset >/dev/null || die "缺少 ipset"

mkdir -p "$STATE_DIR"

# ------------------------------------------------------------
# 3. 备份原有配置
# ------------------------------------------------------------

BACKUP_DIR="/root/vless-reality-backup-$(date +%Y%m%d-%H%M%S)"

mkdir -p "$BACKUP_DIR"

for FILE in \
    "$XRAY_CONFIG" \
    "$NGINX_CONF" \
    "$NGINX_HTTP_CONF"
do
    if [[ -f "$FILE" ]]; then
        mkdir -p "$BACKUP_DIR$(dirname "$FILE")"
        cp -a "$FILE" "$BACKUP_DIR$FILE"
    fi
done

log "配置备份目录：$BACKUP_DIR"

# ------------------------------------------------------------
# 4. 创建网站及证书目录
# ------------------------------------------------------------

mkdir -p "$WEBROOT/.well-known/acme-challenge"
mkdir -p "$CERT_DIR"

chmod 755 "$WEBROOT"
chmod 755 "$WEBROOT/.well-known"
chmod 755 "$WEBROOT/.well-known/acme-challenge"

# ------------------------------------------------------------
# 5. Nginx 临时 HTTP 配置
# ------------------------------------------------------------

log "配置 Nginx HTTP 站点..."

cat > "$NGINX_HTTP_CONF" <<EOF
server {
    listen 80;
    listen [::]:80;

    server_name ${DOMAIN};

    root ${WEBROOT};

    location /.well-known/acme-challenge/ {
        root ${WEBROOT};
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF

nginx -t || die "Nginx 临时配置测试失败"

systemctl enable --now nginx
systemctl reload nginx

# ------------------------------------------------------------
# 6. 安装 acme.sh
# ------------------------------------------------------------

log "安装或检查 acme.sh..."

ACME_SH="/root/.acme.sh/acme.sh"

if [[ ! -x "$ACME_SH" ]]; then

    curl -fsSL https://get.acme.sh | sh -s "email=${EMAIL}"

fi

[[ -x "$ACME_SH" ]] || die "acme.sh 安装失败"

"$ACME_SH" --set-default-ca --server letsencrypt

# ------------------------------------------------------------
# 7. 申请 Let's Encrypt ECDSA 证书
# ------------------------------------------------------------

log "申请 Let's Encrypt ECDSA 证书..."

"$ACME_SH" \
    --issue \
    -d "$DOMAIN" \
    --webroot "$WEBROOT" \
    --keylength ec-384

log "安装证书..."

"$ACME_SH" \
    --install-cert \
    -d "$DOMAIN" \
    --ecc \
    --fullchain-file "${CERT_DIR}/fullchain.pem" \
    --key-file "${CERT_DIR}/privkey.pem" \
    --reloadcmd "systemctl reload nginx"

[[ -s "${CERT_DIR}/fullchain.pem" ]] || die "证书文件不存在"
[[ -s "${CERT_DIR}/privkey.pem" ]] || die "证书私钥不存在"

openssl x509 \
    -in "${CERT_DIR}/fullchain.pem" \
    -noout -dates

# ------------------------------------------------------------
# 8. Nginx 最终配置
# ------------------------------------------------------------

log "配置本机 Nginx 伪装网站..."

cat > "$NGINX_CONF" <<EOF
server {
    listen 127.0.0.1:8443 ssl;

    server_name ${DOMAIN};

    ssl_certificate ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;

    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 10m;

    root ${WEBROOT};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

cat > "${WEBROOT}/index.html" <<EOF
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>${DOMAIN}</title>
</head>
<body>
    <h1>${DOMAIN}</h1>
    <p>This is a personal website.</p>
</body>
</html>
EOF

nginx -t || die "Nginx 最终配置测试失败"

systemctl reload nginx

curl -kfsS \
    --resolve "${DOMAIN}:8443:127.0.0.1" \
    "https://${DOMAIN}:8443/" >/dev/null \
    || die "Nginx 伪装网站测试失败"

log "Nginx 伪装网站正常"

# ------------------------------------------------------------
# 9. 安装最新版 Xray
# ------------------------------------------------------------

log "下载 Xray 官方安装脚本..."

XRAY_INSTALL_SCRIPT="/tmp/xray-install.sh"

curl -fsSL \
    https://github.com/XTLS/Xray-install/raw/main/install-release.sh \
    -o "$XRAY_INSTALL_SCRIPT"

log "安装或更新至最新版 Xray..."

bash "$XRAY_INSTALL_SCRIPT" @ install

[[ -x "$XRAY_BIN" ]] || die "Xray 安装失败"

"$XRAY_BIN" version

# ------------------------------------------------------------
# 10. 生成 REALITY 密钥、UUID、ShortID
# ------------------------------------------------------------

log "生成 REALITY 密钥..."

KEY_OUT="$("$XRAY_BIN" x25519)"

# 兼容旧版：
# Private key: xxx
# Public key: xxx
#
# 兼容中间版本：
# PrivateKey: xxx
# Password: xxx
#
# 兼容新版：
# PrivateKey: xxx
# Password (PublicKey): xxx

PRIVATE_KEY="$(
    printf '%s\n' "$KEY_OUT" |
    awk -F: '
        /^Private([[:space:]]*[Kk]ey|Key):/ {
            sub(/^[^:]*:[[:space:]]*/, "")
            gsub(/\r/, "")
            print
            exit
        }
    '
)"

PUBLIC_KEY="$(
    printf '%s\n' "$KEY_OUT" |
    awk -F: '
        /^(Public[[:space:]]*[Kk]ey|Password)/ {
            sub(/^[^:]*:[[:space:]]*/, "")
            gsub(/\r/, "")
            print
            exit
        }
    '
)"

if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
    echo "$KEY_OUT"
    die "REALITY 密钥解析失败"
fi

UUID="$("$XRAY_BIN" uuid 2>/dev/null || uuidgen)"

SHORT_ID="$(openssl rand -hex 8)"

# ------------------------------------------------------------
# 11. 保留较高 minClientVer
# ------------------------------------------------------------

log "检查原有 minClientVer..."

MIN_CLIENT_VER="$MIN_CLIENT_VER_DEFAULT"

[[ "$MIN_CLIENT_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "默认 minClientVer 格式不正确"

if [[ -f "$XRAY_CONFIG" ]]; then

    jq empty "$XRAY_CONFIG" \
        || die "原 Xray 配置不是有效 JSON，拒绝覆盖"

    OLD_MINS="$(
        jq -r '
        .inbounds[]?
        | select(.tag == "vless-in")
        | .streamSettings.realitySettings.minClientVer // empty
        ' "$XRAY_CONFIG"
    )"

    while IFS= read -r OLD_MIN; do

        [[ -n "$OLD_MIN" ]] || continue

        [[ "$OLD_MIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
            || die "原有 minClientVer 格式异常：$OLD_MIN"

        HIGHER="$(
            printf '%s\n%s\n' "$MIN_CLIENT_VER" "$OLD_MIN" |
            sort -V |
            tail -n1
        )"

        MIN_CLIENT_VER="$HIGHER"

    done <<< "$OLD_MINS"

fi

log "最终 minClientVer：$MIN_CLIENT_VER"

# ------------------------------------------------------------
# 12. 写入 Xray 配置
# ------------------------------------------------------------

log "写入 Xray 配置..."

mkdir -p "$(dirname "$XRAY_CONFIG")"

cat > "$XRAY_CONFIG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-in",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision",
            "email": "auto@${DOMAIN}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${REALITY_TARGET}",
          "xver": 0,
          "serverNames": [
            "${DOMAIN}"
          ],
          "privateKey": "${PRIVATE_KEY}",
          "minClientVer": "${MIN_CLIENT_VER}",
          "shortIds": [
            "${SHORT_ID}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    },
    {
      "tag": "block-cn",
      "protocol": "blackhole",
      "settings": {}
    }
  ],
  "routing": {
    "domainStrategy": "IPOnDemand",
    "rules": [
      {
        "type": "field",
        "inboundTag": [
          "vless-in"
        ],
        "domain": [
          "geosite:cn"
        ],
        "outboundTag": "block-cn"
      },
      {
        "type": "field",
        "inboundTag": [
          "vless-in"
        ],
        "ip": [
          "geoip:cn"
        ],
        "outboundTag": "block-cn"
      }
    ]
  }
}
EOF

# Xray 服务使用 xray 用户运行
if id xray >/dev/null 2>&1; then
    chown root:xray "$XRAY_CONFIG"
    chmod 640 "$XRAY_CONFIG"
fi

# 测试配置
"$XRAY_BIN" run -test -config "$XRAY_CONFIG" \
    || die "Xray 配置测试失败"

systemctl daemon-reload
systemctl enable xray
systemctl restart xray

sleep 2

systemctl is-active --quiet xray \
    || die "Xray 服务启动失败"

log "Xray 启动成功"

# ------------------------------------------------------------
# 13. 安装系统级回国流量屏蔽脚本
# IPv4 + IPv6
# iptables + ip6tables + ipset
# ------------------------------------------------------------

log "安装回国流量屏蔽脚本..."

cat > /usr/local/sbin/vless-reality-firewall.sh <<'FIREWALL'
#!/usr/bin/env bash
set -Eeuo pipefail

STATE="/etc/vless-reality"

IPV4_LIST="${STATE}/china_ipv4.txt"
IPV6_LIST="${STATE}/china_ipv6.txt"

IPV4_URL="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china.txt"
IPV6_URL="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt"

TMP="$(mktemp -d)"

cleanup() {
    ipset destroy cnip_new 2>/dev/null || true
    ipset destroy cnip6_new 2>/dev/null || true
    rm -rf "$TMP"
}

trap cleanup EXIT

log() {
    echo "[INFO] $*"
}

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

mkdir -p "$STATE"

# ------------------------------------------------------------
# 下载 IP 列表
# 下载失败时使用上一份有效列表
# ------------------------------------------------------------

download_list() {

    local url="$1"
    local output="$2"
    local old="$3"

    if curl -fsSL --max-time 60 "$url" -o "$output"; then

        [[ -s "$output" ]] || die "下载到的 IP 文件为空"

    elif [[ -s "$old" ]]; then

        echo "[WARN] IP 列表下载失败，使用已有文件：$old"
        cp "$old" "$output"

    else

        die "IP 列表下载失败，且没有可用的旧文件"

    fi

}

download_list "$IPV4_URL" "$TMP/ipv4_raw" "$IPV4_LIST"
download_list "$IPV6_URL" "$TMP/ipv6_raw" "$IPV6_LIST"

# ------------------------------------------------------------
# 标准化 IP 文件
# ------------------------------------------------------------

awk '
{
    sub(/\r$/, "")
    if (NF && $1 !~ /^#/) print $1
}
' "$TMP/ipv4_raw" > "$TMP/ipv4"

awk '
{
    sub(/\r$/, "")
    if (NF && $1 !~ /^#/) print $1
}
' "$TMP/ipv6_raw" > "$TMP/ipv6"

# ------------------------------------------------------------
# 基础数据检查
#
# 项目自身的 guard 对中国 IPv4/IPv6 列表
# 分别采用 3000 / 1000 行最低检查门槛。
# ------------------------------------------------------------

IPV4_COUNT="$(
    grep -Ec '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$' \
    "$TMP/ipv4" || true
)"

IPV6_COUNT="$(
    grep -Ec '^[0-9a-fA-F:]+(/[0-9]+)?$' \
    "$TMP/ipv6" || true
)"

[[ "$IPV4_COUNT" -ge 3000 ]] \
    || die "IPv4 列表数量异常：$IPV4_COUNT"

[[ "$IPV6_COUNT" -ge 1000 ]] \
    || die "IPv6 列表数量异常：$IPV6_COUNT"

# ------------------------------------------------------------
# 创建活动集合
# ------------------------------------------------------------

ipset create cnip hash:net \
    family inet \
    -exist

ipset create cnip6 hash:net \
    family inet6 \
    -exist

# 清理可能残留的临时集合
ipset destroy cnip_new 2>/dev/null || true
ipset destroy cnip6_new 2>/dev/null || true

# 创建新集合
ipset create cnip_new hash:net \
    family inet \
    hashsize 4096 \
    maxelem 262144

ipset create cnip6_new hash:net \
    family inet6 \
    hashsize 4096 \
    maxelem 262144

# ------------------------------------------------------------
# 导入 IPv4
# ------------------------------------------------------------

while IFS= read -r cidr; do

    [[ -n "$cidr" ]] || continue

    ipset add cnip_new "$cidr" -exist

done < "$TMP/ipv4"

# ------------------------------------------------------------
# 导入 IPv6
# ------------------------------------------------------------

while IFS= read -r cidr; do

    [[ -n "$cidr" ]] || continue

    ipset add cnip6_new "$cidr" -exist

done < "$TMP/ipv6"

# ------------------------------------------------------------
# 检查导入结果
# ------------------------------------------------------------

ACTUAL_IPV4="$(
    ipset list cnip_new |
    awk '/Number of entries:/ {print $4}'
)"

ACTUAL_IPV6="$(
    ipset list cnip6_new |
    awk '/Number of entries:/ {print $4}'
)"

[[ "${ACTUAL_IPV4:-0}" -ge 3000 ]] \
    || die "IPv4 集合导入异常"

[[ "${ACTUAL_IPV6:-0}" -ge 1000 ]] \
    || die "IPv6 集合导入异常"

# ------------------------------------------------------------
# 原子交换集合
# 新集合完全构建后才替换旧集合
# ------------------------------------------------------------

ipset swap cnip_new cnip
ipset swap cnip6_new cnip6

# 更新本地数据文件
install -m 644 "$TMP/ipv4" "$IPV4_LIST"
install -m 644 "$TMP/ipv6" "$IPV6_LIST"

# ------------------------------------------------------------
# IPv4 防火墙规则
# ------------------------------------------------------------

iptables -N VLESS_REALITY_CN_OUT 2>/dev/null || true

iptables -F VLESS_REALITY_CN_OUT

# 已建立连接及相关回包放行
# 避免影响来自中国客户端的已有连接

iptables -A VLESS_REALITY_CN_OUT \
    -m conntrack \
    --ctstate ESTABLISHED,RELATED \
    -j RETURN

# 新建及其他非已建立连接到中国 IPv4 的流量 DROP

iptables -A VLESS_REALITY_CN_OUT \
    -m set \
    --match-set cnip dst \
    -j DROP

iptables -A VLESS_REALITY_CN_OUT -j RETURN

# 在 OUTPUT 前部加入规则，避免被普通放行规则提前绕过

iptables -C OUTPUT -j VLESS_REALITY_CN_OUT 2>/dev/null || \
    iptables -I OUTPUT 1 -j VLESS_REALITY_CN_OUT

# ------------------------------------------------------------
# IPv6 防火墙规则
# ------------------------------------------------------------

ip6tables -N VLESS_REALITY_CN_OUT 2>/dev/null || true

ip6tables -F VLESS_REALITY_CN_OUT

# 已建立连接及相关回包放行

ip6tables -A VLESS_REALITY_CN_OUT \
    -m conntrack \
    --ctstate ESTABLISHED,RELATED \
    -j RETURN

# 新建及其他非已建立连接到中国 IPv6 的流量 DROP

ip6tables -A VLESS_REALITY_CN_OUT \
    -m set \
    --match-set cnip6 dst \
    -j DROP

ip6tables -A VLESS_REALITY_CN_OUT -j RETURN

ip6tables -C OUTPUT -j VLESS_REALITY_CN_OUT 2>/dev/null || \
    ip6tables -I OUTPUT 1 -j VLESS_REALITY_CN_OUT

# ------------------------------------------------------------
# 完成
# ------------------------------------------------------------

log "IPv4 IP 数量：$ACTUAL_IPV4"
log "IPv6 IP 数量：$ACTUAL_IPV6"

log "IPv4 回国流量屏蔽规则已应用"
log "IPv6 回国流量屏蔽规则已应用"

FIREWALL

chmod 700 /usr/local/sbin/vless-reality-firewall.sh

# 首次应用屏蔽规则
/usr/local/sbin/vless-reality-firewall.sh

# ------------------------------------------------------------
# 14. 防火墙 systemd 服务
# ------------------------------------------------------------

cat > /etc/systemd/system/vless-reality-firewall.service <<'EOF'
[Unit]
Description=VLESS REALITY China Traffic Firewall
After=network-online.target
Wants=network-online.target
Before=xray.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vless-reality-firewall.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# ------------------------------------------------------------
# 15. 中国 IP 列表定期更新服务
# ------------------------------------------------------------

cat > /etc/systemd/system/vless-reality-cnip.service <<'EOF'
[Unit]
Description=Update China IPv4 IPv6 IP Lists
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vless-reality-firewall.sh
EOF

cat > /etc/systemd/system/vless-reality-cnip.timer <<'EOF'
[Unit]
Description=Weekly China IP List Refresh

[Timer]
OnCalendar=Sun *-*-* 04:40:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload

systemctl enable --now vless-reality-firewall.service
systemctl enable --now vless-reality-cnip.timer

# ------------------------------------------------------------
# 16. Xray 每周自动更新脚本
# 备份二进制及 GeoIP / GeoSite
# 更新失败自动回滚
# ------------------------------------------------------------

log "安装 Xray 自动更新脚本..."

cat > /usr/local/sbin/vless-reality-update.sh <<'UPDATE'
#!/usr/bin/env bash
set -Eeuo pipefail

BIN="/usr/local/bin/xray"
CONFIG="/usr/local/etc/xray/config.json"
DAT_DIR="/usr/local/share/xray"

INSTALL_SCRIPT="/tmp/xray-install.sh"

BACKUP_DIR="$(mktemp -d /var/backups/vless-reality-update.XXXXXX)"

LOCK_FILE="/run/lock/vless-reality-update.lock"

mkdir -p /run/lock

exec 9>"$LOCK_FILE"

if ! flock -n 9; then
    echo "[INFO] 已有 Xray 更新任务运行，退出"
    exit 0
fi

log() {
    echo "[INFO] $*"
}

err() {
    echo "[ERROR] $*" >&2
}

cleanup() {
    rm -rf "$BACKUP_DIR"
}

trap cleanup EXIT

[[ -x "$BIN" ]] || {
    err "Xray 二进制不存在"
    exit 1
}

[[ -f "$CONFIG" ]] || {
    err "Xray 配置不存在"
    exit 1
}

# ------------------------------------------------------------
# 备份旧版本
# ------------------------------------------------------------

log "备份原 Xray 二进制..."

cp -a "$BIN" "$BACKUP_DIR/xray"

mkdir -p "$BACKUP_DIR/geodata"

for FILE in geoip.dat geosite.dat; do

    if [[ -f "${DAT_DIR}/${FILE}" ]]; then
        cp -a "${DAT_DIR}/${FILE}" "$BACKUP_DIR/geodata/${FILE}"
        touch "$BACKUP_DIR/geodata/${FILE}.present"
    fi

done

# ------------------------------------------------------------
# 失败回滚
# ------------------------------------------------------------

rollback() {

    err "更新失败，开始恢复旧版 Xray..."

    cp -a "$BACKUP_DIR/xray" "$BIN"

    mkdir -p "$DAT_DIR"

    for FILE in geoip.dat geosite.dat; do

        if [[ -f "$BACKUP_DIR/geodata/${FILE}.present" ]]; then

            cp -a "$BACKUP_DIR/geodata/${FILE}" "${DAT_DIR}/${FILE}"

        else

            rm -f "${DAT_DIR}/${FILE}"

        fi

    done

    systemctl daemon-reload

    if systemctl restart xray; then

        sleep 2

        if systemctl is-active --quiet xray; then
            log "旧版 Xray 已成功恢复"
        else
            err "旧版 Xray 恢复后仍未正常运行"
        fi

    else

        err "旧版 Xray 重启失败，请检查服务日志"

    fi

}

# ------------------------------------------------------------
# 下载官方更新脚本
# ------------------------------------------------------------

log "获取 Xray 官方安装脚本..."

if ! curl -fsSL \
    https://github.com/XTLS/Xray-install/raw/main/install-release.sh \
    -o "$INSTALL_SCRIPT"; then

    err "无法获取 Xray 官方安装脚本"
    exit 1

fi

# ------------------------------------------------------------
# 安装最新版
#
# --manually-restart-later:
# 安装期间不自动停止或重启 Xray
#
# --no-update-service:
# 不覆盖已经存在的 systemd 服务文件
# ------------------------------------------------------------

log "更新 Xray..."

if ! bash "$INSTALL_SCRIPT" @ install \
    --manually-restart-later \
    --no-update-service; then

    rollback
    exit 1

fi

# ------------------------------------------------------------
# 检查新版本配置
# ------------------------------------------------------------

log "检查新版本配置..."

if ! "$BIN" run -test -config "$CONFIG"; then

    err "新版本配置测试失败"

    rollback

    exit 1

fi

# ------------------------------------------------------------
# 重启 Xray
# ------------------------------------------------------------

log "重启 Xray..."

if ! systemctl restart xray; then

    rollback

    exit 1

fi

sleep 3

if ! systemctl is-active --quiet xray; then

    err "新版本 Xray 启动失败"

    rollback

    exit 1

fi

# ------------------------------------------------------------
# 最终结果
# ------------------------------------------------------------

log "Xray 更新成功"

"$BIN" version

log "服务运行正常"

UPDATE

chmod 700 /usr/local/sbin/vless-reality-update.sh

# ------------------------------------------------------------
# 17. Xray 每周自动更新 systemd
# ------------------------------------------------------------

cat > /etc/systemd/system/vless-reality-update.service <<'EOF'
[Unit]
Description=Weekly Xray Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vless-reality-update.sh
EOF

cat > /etc/systemd/system/vless-reality-update.timer <<'EOF'
[Unit]
Description=Weekly Xray Update Timer

[Timer]
OnCalendar=Sun *-*-* 04:20:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload

systemctl enable --now vless-reality-update.timer

# ------------------------------------------------------------
# 18. 生成客户端信息
# ------------------------------------------------------------

HOST_FOR_LINK="$DOMAIN"

VLESS_URL="vless://${UUID}@${HOST_FOR_LINK}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#${DOMAIN}"

cat > "$CLIENT_INFO" <<EOF
================================================
         VLESS + Vision + REALITY
================================================

域名：${DOMAIN}
VPS IP：${SERVER_IP:-未获取}

协议：VLESS
传输：TCP
端口：443
Flow：xtls-rprx-vision
Security：REALITY

SNI：${DOMAIN}
Fingerprint：chrome

UUID：${UUID}
PrivateKey：${PRIVATE_KEY}
PublicKey：${PUBLIC_KEY}
ShortID：${SHORT_ID}

minClientVer：${MIN_CLIENT_VER}

REALITY Target：
${REALITY_TARGET}

Nginx：
127.0.0.1:8443

TLS Certificate：
${CERT_DIR}/fullchain.pem

================================================

VLESS 链接：

${VLESS_URL}

================================================
EOF

chmod 600 "$CLIENT_INFO"

# ------------------------------------------------------------
# 19. 最终检查
# ------------------------------------------------------------

log "执行最终检查..."

nginx -t || die "Nginx 配置异常"

"$XRAY_BIN" run -test -config "$XRAY_CONFIG" \
    || die "Xray 配置异常"

systemctl is-active --quiet nginx \
    || die "Nginx 服务异常"

systemctl is-active --quiet xray \
    || die "Xray 服务异常"

systemctl is-active --quiet vless-reality-firewall.service \
    || die "防火墙服务异常"

systemctl is-enabled --quiet vless-reality-update.timer \
    || die "Xray 自动更新定时器未启用"

systemctl is-enabled --quiet vless-reality-cnip.timer \
    || die "中国 IP 列表更新定时器未启用"

# ------------------------------------------------------------
# 20. 输出安装结果
# ------------------------------------------------------------

echo
echo "================================================"
echo "          VLESS REALITY 安装完成"
echo "================================================"

echo "域名：${DOMAIN}"
echo "VPS IP：${SERVER_IP:-未获取}"
echo "Xray：$(/usr/local/bin/xray version | head -n 1)"
echo "minClientVer：${MIN_CLIENT_VER}"

echo
echo "===== 服务状态 ====="

systemctl is-active nginx
systemctl is-active xray
systemctl is-active vless-reality-firewall.service

echo
echo "===== IP 集合 ====="

ipset list cnip | grep "Number of entries"
ipset list cnip6 | grep "Number of entries"

echo
echo "===== 自动更新 ====="

systemctl is-active vless-reality-update.timer
systemctl is-active vless-reality-cnip.timer

echo
echo "===== 客户端配置 ====="

echo "保存位置：${CLIENT_INFO}"

echo "===== 备份位置 ====="

echo "$BACKUP_DIR"

echo "================================================"

echo

cat "$CLIENT_INFO"

log "全部安装完成"
